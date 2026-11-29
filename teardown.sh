#!/usr/bin/env bash
# Saves a session's reusable state from the GPU VM to this machine, before the
# VM is destroyed.
#
# Run it on the laptop, not the VM: ./teardown.sh [host]
# It copies .env (the API key and allow list) and Caddy's data volume (the
# certificate) to ~/cloud-model-saved/. The next session copies them back up
# so the key stays the same and Let's Encrypt isn't asked for a new
# certificate each time.
#
# Limits:
# - It does not destroy the VM; do that in the Vultr console afterwards,
#   since a stopped VM is still billed.
# - It assumes the repo was cloned to ~/cloud-model on the VM as root.
set -euo pipefail

host="${1:-llm.gpu.devicefly.com}"
out="$HOME/cloud-model-saved"
mkdir -p "$out"
chmod 700 "$out"

echo "==> Saving .env and the certificate from root@${host} to ${out}"
# Write to temporary names first so a failed copy never replaces a good save.
scp "root@${host}:cloud-model/.env" "$out/.env.new"
ssh "root@${host}" 'docker run --rm -v caddy_data:/data:ro caddy:2.11.9-alpine tar czf - -C /data .' \
  > "$out/caddy_data.tgz.new"
[[ -s "$out/caddy_data.tgz.new" ]] || { echo "ERROR: the certificate archive is empty" >&2; exit 1; }
mv "$out/.env.new" "$out/.env"
mv "$out/caddy_data.tgz.new" "$out/caddy_data.tgz"
chmod 600 "$out/.env" "$out/caddy_data.tgz"

ls -l "$out"
echo "==> Saved. Now destroy the VM in the Vultr console (stopping it still bills)."
