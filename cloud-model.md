# Runbook: launch a model on a cloud GPU

These are the steps to run `Qwen/Qwen3-8B` on a Vultr L40S from this repo. Each step says what to run, what you should see, and why it matters. The design and the reasons behind it are in [plan.md](plan.md).

Part A is done once. Parts B to D repeat for every session. **A session ends with the VM destroyed**, because Vultr bills a stopped VM.

Commands marked **laptop** run on your own machine. Commands marked **VM** run on the GPU server.

---

## A. One-time setup

### A1. Find your home IP (laptop)
```bash
curl -4 ifconfig.me
```
Write it down. The firewall and Caddy use it to let only you, and the server that calls the model, in.

### A2. Reserve an IP (Vultr console)
1. Go to **Network → Reserved IPs → Add**.
2. Pick IPv4, and the **same region** you'll deploy the L40S in. Check on the GPU deploy page which regions have it.
3. Check that a reserved IP can be attached to a Cloud GPU instance in that region.

**Why:** the DNS name and the firewall rules point at this address, so they survive every rebuild. Without it, the DNS record changes every session. It costs a few dollars a month.

### A3. Create a firewall group (Vultr console)
1. Go to **Network → Firewall → Add Firewall Group**, named for example `gpu-model`.
2. Add two IPv4 rules:
   - **SSH**, TCP 22, from `<home IP>/32`.
   - **HTTPS**, TCP 443, from anywhere (`0.0.0.0/0`).

**Why 443 from anywhere:** Let's Encrypt has to reach Caddy to issue the certificate, and Caddy's own allow list then answers 403 to everyone else.

**Why this group and not ufw:** ports that Docker publishes bypass ufw, so this group is the real firewall.

### A4. Add the DNS record
Where the domain's DNS is hosted, add:

| Type | Name | Value | TTL |
|---|---|---|---|
| A | `llm.gpu` | the reserved IP | 300 |

Check it from the laptop: `dig +short llm.gpu.devicefly.com` should print the reserved IP. It can take a few minutes.

### A5. Make the saved-state folder (laptop)
```bash
mkdir -p ~/cloud-model-saved && chmod 700 ~/cloud-model-saved
```
`teardown.sh` keeps the API key and the certificate here between sessions. It is outside the repo on purpose, so the key never reaches git.

---

## B. Launch a session

### B1. Deploy the GPU VM (Vultr console)
1. Go to **Deploy → Cloud GPU → NVIDIA L40S, 48 GB**, in the reserved IP's region.
2. **Image:** pick one with the NVIDIA driver and Docker preinstalled, such as Vultr's GPU-ready Ubuntu image or a Docker marketplace image on a GPU plan. If the one you pick lacks Docker, see E3.
3. **SSH key:** add your laptop's public key (`cat ~/.ssh/id_ed25519.pub`).
4. **Firewall group:** `gpu-model`.
5. **Reserved IP:** attach it, during deploy if it's offered, or afterwards on the instance's page.
6. Deploy, and wait until the instance shows **Running**.

If no L40S is available, or the account needs a GPU quota request, stop here and contact Vultr support. Don't wait: the credit expires on 2026-12-06.

### B2. Check the GPU (laptop)
```bash
ssh-keygen -R llm.gpu.devicefly.com        # each new VM has a new host key
ssh root@llm.gpu.devicefly.com nvidia-smi
```
Answer `yes` to the host-key prompt. You should see **NVIDIA L40S** with about **46 GB** of memory and no processes running.

### B3. Clone this repo onto the VM (laptop)
```bash
ssh root@llm.gpu.devicefly.com git clone https://github.com/mcharls-git/cloud-model.git
```
The repo is public, so the VM needs no GitHub credentials.

### B4. Restore the saved key and certificate (laptop; skip this on the very first session)
```bash
scp -r ~/cloud-model-saved root@llm.gpu.devicefly.com:cloud-model/saved
```
This brings back the same API key, so clients need no change, and the same certificate, so Let's Encrypt isn't asked again.

### B5. Start the model (laptop → VM)
```bash
ssh -t root@llm.gpu.devicefly.com cloud-model/setup.sh
```
What happens:
1. It checks the GPU and Docker.
2. **First session only:** it creates `.env` and asks two questions:
   - the **public name**: press Enter to accept `llm.gpu.devicefly.com`;
   - the **allowed IPs**: the calling server's IP and your home IP, separated by a space (not a comma).

   Then it generates an API key.
3. It pulls the vLLM image (several GB) and the Caddy image, and starts both.
4. It prints a progress line every 15 seconds while vLLM downloads the model (about 16 GB) and loads it on the GPU. The first time, this takes 5–15 minutes.
5. It ends with **Ready**, the URL, the model name and the **API key**. Keep the key for the tests.

### B6. Look around (VM, optional, and worth it for learning)
```bash
ssh root@llm.gpu.devicefly.com
cd cloud-model
docker compose ps             # both services Up; vllm shows (healthy)
docker compose logs -f vllm   # model load, KV-cache size, then one line per request
nvidia-smi                    # vLLM takes about 90% of GPU memory by design
```
vLLM reserves most of the GPU memory up front as KV cache, which holds the context of requests in flight. So 40+ GB in use is normal, even with an 8B model.

---

## C. Test it

Run these from an **allowed** address: your laptop at home, or the server that will call the model. Set two variables first:
```bash
URL=https://llm.gpu.devicefly.com/v1
KEY=<the API key setup.sh printed>
```

### C1. The model is listed
```bash
curl -s $URL/models -H "Authorization: Bearer $KEY"
```
**Expect:** JSON containing `"id":"Qwen/Qwen3-8B"`.

### C2. A plain chat, with no thinking
```bash
curl -s $URL/chat/completions -H "Authorization: Bearer $KEY" -H "Content-Type: application/json" -d '{
  "model": "Qwen/Qwen3-8B",
  "messages": [{"role": "user", "content": "In one sentence, what is a GPU?"}]
}'
```
**Expect:** an answer in `choices[0].message.content`, with no `<think>` text and no reasoning field filled in.

### C3. A tool call
```bash
curl -s $URL/chat/completions -H "Authorization: Bearer $KEY" -H "Content-Type: application/json" -d '{
  "model": "Qwen/Qwen3-8B",
  "messages": [{"role": "user", "content": "Turn the living room light on."}],
  "tools": [{"type": "function", "function": {
    "name": "write_tag",
    "description": "Set a device tag to a value",
    "parameters": {"type": "object",
      "properties": {"tag": {"type": "string"}, "value": {"type": "string"}},
      "required": ["tag", "value"]}}}]
}'
```
**Expect:** `"finish_reason":"tool_calls"`, and `message.tool_calls[0].function` naming `write_tag` with JSON arguments.

### C4. Streaming arrives in pieces
```bash
curl -N $URL/chat/completions -H "Authorization: Bearer $KEY" -H "Content-Type: application/json" -d '{
  "model": "Qwen/Qwen3-8B", "stream": true,
  "messages": [{"role": "user", "content": "Count from 1 to 30, one number per line."}]
}'
```
**Expect:** `data: {...}` lines appearing one by one as they are generated, ending with `data: [DONE]`. If everything appears at once, something is buffering the stream.

### C5. No key means no access
```bash
curl -s -o /dev/null -w "%{http_code}\n" $URL/models
```
**Expect:** `401`.

### C6. Other addresses are refused
The VM's own address isn't on the allow list, so it makes an easy outside caller:
```bash
ssh root@llm.gpu.devicefly.com "curl -s -o /dev/null -w '%{http_code}\n' https://llm.gpu.devicefly.com/v1/models"
```
**Expect:** `403`. A phone on mobile data, opening the URL in a browser, should also get **forbidden**.

### C7. Record the speed
Watch `docker compose logs -f vllm` during C4. vLLM logs the **generation throughput** in tokens per second about every 10 seconds. Also note the time to the first token: how long C4 takes to print its first `data:` line. Write both in plan.md's **Notes**. They set the client's request timeout later.

---

## D. End a session

### D1. Save the key and certificate (laptop)
```bash
cd ~/cloud-model && ./teardown.sh
```
**Expect:** `~/cloud-model-saved/` lists `.env` and `caddy_data.tgz`.

### D2. Destroy the VM (Vultr console)
On the instance's page, choose **Destroy**. Not Stop: **a stopped VM is still billed**.

The reserved IP, the firewall group and the DNS record stay for next time.

### D3. Check the billing (Vultr console)
**Billing** should show no running GPU instance. The reserved IP keeps a small monthly charge.

---

## E. Troubleshooting

| Symptom | Likely cause and fix |
|---|---|
| **E1.** `ssh` hangs | The firewall group's SSH rule doesn't match your current home IP (A1). Update the rule. |
| **E2.** `WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED` | A new VM has a new host key. Run `ssh-keygen -R llm.gpu.devicefly.com`. |
| **E3.** setup.sh says docker or nvidia-smi is not found | The image lacks it. Install Docker with `curl -fsSL https://get.docker.com \| sh`, and the driver and container toolkit with NVIDIA's guide for the Ubuntu version. Next time, pick a GPU-ready image. |
| **E4.** `could not select device driver "nvidia"` | The NVIDIA container toolkit isn't set up for Docker. Run `nvidia-ctk runtime configure --runtime=docker && systemctl restart docker`. |
| **E5.** vLLM exits with `CUDA out of memory` | `MAX_MODEL_LEN` or the model is too big for the card. Lower `MAX_MODEL_LEN` in `.env`, then `docker compose up -d`. |
| **E6.** vLLM exits with `unrecognized arguments` | The pinned vLLM doesn't know a flag. Check the image tag in `compose.yaml`. |
| **E7.** The browser or curl shows a certificate error | Caddy couldn't get a certificate. Check that the A record points at the VM (A4) and that 443 is open to all (A3). Then read `docker compose logs caddy`. |
| **E8.** `502` from the URL | Caddy is up but vLLM isn't ready yet. Wait for setup.sh's **Ready**, or check `docker compose logs vllm`. |
| **E9.** `403` from your own laptop | Your home IP changed. Edit `ALLOWED_IPS` in `~/cloud-model/.env` on the VM, run `docker compose up -d`, and fix the firewall rule too. |

---

## F. Try another model

On the VM:
1. Edit `MODEL=` in `~/cloud-model/.env`, for example `Qwen/Qwen3-30B-A3B-FP8`.
2. Run `docker compose up -d`. vLLM restarts, downloads the new weights and loads them, and you can follow it with `docker compose logs -f vllm`.

Use the new model name in the curl tests. The tool parser and reasoning parser in `compose.yaml` fit the Qwen3 family; other families may need different ones.
