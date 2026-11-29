# Plan: a self-hosted model on a cloud GPU, rebuilt from this repo

## Objective
Set up the Docker environment for serving an open model on a GPU once, and check it into this public GitHub repo. Then, whenever you want to run your own model:
1. create a GPU VM;
2. `git clone` this repo onto it;
3. run one script, which gives an HTTPS, OpenAI-compatible endpoint.

This is a testbed and a learning exercise, so the setup is meant to be easy and every step is explained. The step-by-step runbook is [cloud-model.md](cloud-model.md).

The first target is `Qwen/Qwen3-8B` on a Vultr L40S. A $200 Vultr credit covers about 120 GPU hours and runs out on **2026-12-06**.

## Design
- **One GPU VM, not a cluster.**
  - The card is a Vultr L40S with 48 GB, at about $1.67/hour.
  - Qwen3 8B at full precision (BF16) takes about 16 GB, which leaves room for the KV cache and larger models later.
  - The 96 GB plan is two cards, and only matters for 32B at full precision.
- **vLLM** serves the model through an OpenAI-compatible API (`/v1/chat/completions`), with:
  - **thinking off** by default, for faster replies (`--default-chat-template-kwargs '{"enable_thinking": false}'`);
  - **tool calls** (`--enable-auto-tool-choice --tool-call-parser hermes`);
  - **Qwen3's reasoning parser**, so that any thinking, if a request turns it on, is split out of the reply text.
- **Caddy** is in front for HTTPS, at `llm.gpu.devicefly.com` on port 443. It gets its Let's Encrypt certificate on its own.
- **Two locks:**
  - an IP allow list in Caddy, which guards every path: the server that will call the model, plus your home IP;
  - vLLM's API key, which guards `/v1`. vLLM leaves `/health`, `/metrics` and `/version` open, so the allow list is their only lock.
- **A Vultr reserved IP and firewall group** outlive each VM, so the DNS record and the firewall rules don't change between sessions.
- **The VM runs only during a test session** and is destroyed after it, because Vultr bills a stopped VM.

## Why those choices
- **Port 443 and a public name.** The client that will use this model (a DeviceFly page agent) only accepts a server on the default port with a public address. So `:8000` and a private network are both ruled out.
- **A two-label name** (`llm.gpu.…`). One label below the domain is where tenant sites live, so a name like `gpu.devicefly.com` could later be claimed by a site. A two-label name never can.
- **The certificate is saved between sessions.** Let's Encrypt allows about 5 duplicate certificates per name per week, and daily rebuilds would hit that. `teardown.sh` saves Caddy's data, and the next session restores it.
- **The API key is saved too,** so the client's connection keeps working from one session to the next.

## Files
| File | Where it runs | What it does |
|---|---|---|
| `compose.yaml` | VM | Two services. `vllm` is pinned to `v0.34.0`, uses the GPU, is reachable only on the compose network, keeps a Hugging Face cache volume and has a health check. `caddy` is published on 443 only. |
| `Caddyfile` | VM | Serves `SITE_NAME`, answers 403 to addresses outside `ALLOWED_IPS`, and proxies to `vllm:8000` with streaming unbuffered (`flush_interval -1`). |
| `.env.example` | VM | The settings: `SITE_NAME`, `MODEL`, `MAX_MODEL_LEN`, `ALLOWED_IPS`, `VLLM_API_KEY`. It is copied to `.env`, which is gitignored. |
| `setup.sh` | VM | Checks the GPU and Docker. Makes `.env` (asking for the site name and the allowed IPs, checking both, and generating the key) or restores a saved one, and restores the saved certificate. Runs `docker compose up -d`, waits for the model with a progress line (stopping early if vLLM crashes or Caddy isn't running), and prints the URL and key. |
| `teardown.sh` | Laptop | Copies `.env` and the certificate volume from the VM to `~/cloud-model-saved/`. |
| `.gitignore` | | Keeps `.env` and saved state out of git. |

## Build steps
1. Write the files above. Validate them with:
   - `docker compose config`;
   - `caddy adapt`;
   - `bash -n` and `shellcheck`.
2. Review them, commit, and push to the public GitHub repo.
3. Run the runbook (cloud-model.md): one-time Vultr setup, then launch, test and teardown.

## Risks
- **The thinking-off flag** must exist in the pinned vLLM. Checked: `default_chat_template_kwargs` is in `vllm/entrypoints/common/cli_args.py` at `v0.34.0`. If a later version drops it, vLLM exits at start with an "unrecognized arguments" error; the fallback is putting `/no_think` in the prompt.
- **The model downloads again each session** (about 16 GB, a few minutes), because the VM and its disk are destroyed. Keeping it would take a Vultr block-storage volume, which is out of scope.
- **Port 80 is closed in the firewall group.** Caddy then gets its certificate with the TLS-ALPN challenge on 443, which works.
- **The reserved IP must attach to a GPU plan.** If it can't, the DNS A record has to change every session.
- **Your home IP can change.** If it does, edit `ALLOWED_IPS` in `.env` and run `docker compose up -d`, and update the firewall group's SSH rule.
- **No GPU stock or a quota request.** If no L40S is free, or the account needs a GPU quota request, the deadline is close, so raise it at once.

## Later, not in this step
- **Connect a DeviceFly page agent** to the model:
  - a chat connection with base URL `https://llm.gpu.devicefly.com/v1`, the API key, the model `Qwen/Qwen3-8B` and a context window of 32768;
  - check that its tag tools (`write_tag`) work;
  - the agent's prompt plus its tools list must fit in the context window.
- **Client fixes found while testing:**
  - token usage: vLLM streams usage only when asked with `stream_options.include_usage`;
  - reading `reasoning_content` if thinking is ever turned on.
- **Larger models on the same card:**
  - `Qwen/Qwen3-30B-A3B-FP8` (mixture of experts, about 31 GB, fast);
  - `Qwen/Qwen3-32B-FP8` (about 33 GB, slower, smarter).

  32B at full precision needs the two-card plan and `--tensor-parallel-size 2`.

## Notes
(Results per session go here: first-token time, tokens per second, problems hit.)
