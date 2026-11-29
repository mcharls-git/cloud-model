#!/usr/bin/env bash
# Brings the model server up on a fresh GPU VM, from a clone of this repo.
#
# Run it from the repo folder on the VM. It is safe to run again: an existing
# .env and certificate are kept, and `docker compose up -d` only changes what
# differs.
#
# Before the first run of a session, teardown.sh's saved files can be copied
# into ./saved (see cloud-model.md). Restoring them keeps the same API key, so
# clients need no change, and the same certificate, which avoids Let's
# Encrypt's limit of about 5 duplicate certificates per name per week.
#
# Limits:
# - Assumes the VM image already has the NVIDIA driver, Docker and the NVIDIA
#   container toolkit. It checks for the driver and Docker but installs
#   nothing; a missing toolkit shows up as a compose error.
# - Waits up to 45 minutes for the model to load, which covers the first
#   download on a normal cloud link.
set -euo pipefail
# .env and the restored certificate hold secrets: create them owner-only.
umask 077
cd "$(dirname "$0")"

say() { printf '\n==> %s\n' "$*"; }
die() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

say "Checking the GPU and Docker"
command -v nvidia-smi >/dev/null || die "nvidia-smi not found: pick a Vultr image with the NVIDIA driver"
nvidia-smi --query-gpu=name,memory.total --format=csv,noheader
command -v docker >/dev/null || die "docker not found: pick a Vultr image with Docker"
docker compose version >/dev/null || die "the docker compose plugin is missing"

if [[ -f .env ]]; then
  say "Keeping the existing .env"
elif [[ -f saved/.env ]]; then
  say "Restoring .env from saved/"
  cp saved/.env .env
else
  say "First run: creating .env"
  default_site=$(sed -n 's/^SITE_NAME=//p' .env.example)
  read -r -p "Public name for the model, its DNS A record pointing here [${default_site}]: " site
  site=${site:-$default_site}
  [[ "$site" =~ ^[A-Za-z0-9.-]+$ ]] || die "the name may contain only letters, digits, dots and dashes"
  echo "Enter the addresses allowed to call the model, separated by spaces."
  echo "Usually the server that will use it, plus your home IP (curl -4 ifconfig.me)."
  read -r -p "Allowed IPs: " ips
  # Caddy wants spaces between addresses; a comma or quote would break it or the .env file.
  [[ "$ips" =~ ^[0-9A-Fa-f:./\ ]+$ && "$ips" =~ [0-9] ]] || die "enter IPs or CIDR ranges separated by spaces"
  key=$(openssl rand -hex 32)
  # Build it whole in a temp file so a failure never leaves a half-edited .env behind.
  grep -vE '^(SITE_NAME|ALLOWED_IPS|VLLM_API_KEY)=' .env.example > .env.tmp
  printf 'SITE_NAME=%s\nALLOWED_IPS="%s"\nVLLM_API_KEY=%s\n' "$site" "$ips" "$key" >> .env.tmp
  mv .env.tmp .env
fi
chmod 600 .env

# Read .env for the values printed below; compose reads it on its own.
set -a; source .env; set +a

if [[ -f saved/caddy_data.tgz ]] && ! docker volume inspect caddy_data >/dev/null 2>&1; then
  say "Restoring the saved certificate"
  docker volume create caddy_data >/dev/null
  docker run --rm -v caddy_data:/data -v "$PWD/saved:/in:ro" caddy:2.11.9-alpine \
    tar xzf /in/caddy_data.tgz -C /data
fi

say "Starting vLLM and Caddy (the first pull of the vLLM image takes a few minutes)"
docker compose up -d

say "Waiting for ${MODEL} to download and load"
deadline=$((SECONDS + 45 * 60))
while :; do
  cid=$(docker compose ps -q vllm)
  [[ -n "$cid" ]] || die "the vllm container is missing; run: docker compose ps -a"
  state=$(docker inspect -f '{{.State.Status}} {{.State.Health.Status}}' "$cid")
  case "$state" in
    "running healthy") break ;;
    # restart: unless-stopped turns a crash into a restart loop, so treat restarts as fatal too.
    exited*|dead*|restarting*)
      docker compose logs --tail 40 vllm
      die "vLLM stopped; the log above says why (an unknown flag means the pinned vLLM is too old)" ;;
  esac
  (( SECONDS < deadline )) || { docker compose logs --tail 40 vllm; die "vLLM was not ready after 45 minutes"; }
  # One line of progress, so a long download doesn't look like a hang.
  printf '  %s | %s\n' "$state" "$(docker compose logs --tail 1 --no-log-prefix vllm 2>/dev/null | cut -c1-110)"
  sleep 15
done

caddy_state=$(docker inspect -f '{{.State.Status}}' "$(docker compose ps -q caddy)")
if [[ "$caddy_state" != running ]]; then
  docker compose logs --tail 40 caddy
  die "Caddy is ${caddy_state}; the log above says why (often a malformed ALLOWED_IPS)"
fi

say "Ready"
cat <<MSG
  URL:     https://${SITE_NAME}/v1
  Model:   ${MODEL}
  API key: ${VLLM_API_KEY}

  Test from an allowed address with the curl commands in cloud-model.md.
  Watch the logs:  docker compose logs -f
  If HTTPS fails, check the certificate:  docker compose logs caddy
MSG
