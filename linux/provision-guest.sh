#!/bin/bash
# platform-linux guest setup, run as root by `vmctl provision linux`.
# Prepended by vmctl: SWAP_GB RUNNER_IMAGE DSI_COMMIT DSI_COMPOSE_SHA DSI_SMOKE_SHA.
# Installs Docker for the operator and infra's unchanged runner compose project.
# Idempotent.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

# DNS: Softnet blocks the Mac's gateway, which is also the DHCP resolver.
# cloud-init's netplan names the interface "all", so the override uses it too.
install -d /etc/systemd/resolved.conf.d
printf '[Resolve]\nDNS=1.1.1.1 9.9.9.9\nFallbackDNS=\nDomains=~.\n' > /etc/systemd/resolved.conf.d/10-public-dns.conf
printf 'network:\n  version: 2\n  ethernets:\n    all:\n      dhcp4-overrides:\n        use-dns: false\n' > /etc/netplan/99-no-dhcp-dns.yaml
chmod 600 /etc/netplan/99-no-dhcp-dns.yaml
printf 'network: {config: disabled}\n' > /etc/cloud/cloud.cfg.d/99-disable-network-config.cfg
netplan apply 2>/dev/null || true
systemctl restart systemd-resolved

# Softnet lets the Mac connect in, so no SSH and no usable admin password.
# The operator uses `tart exec` (guest agent over vsock).
passwd -l admin >/dev/null
systemctl disable --now ssh.socket ssh.service >/dev/null 2>&1 || true

# Swap: the workspace test build links ~8 binaries at once at ~3.3 GB each;
# without swap the kernel OOM-kills ld. Swap turns that peak into a slowdown.
if [ "${SWAP_GB:-0}" -gt 0 ] && ! swapon --show=NAME --noheadings | grep -x /swapfile >/dev/null; then
  fallocate -l "${SWAP_GB}G" /swapfile && chmod 600 /swapfile && mkswap -q /swapfile && swapon /swapfile
  grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

# Docker Engine is operator-only: the runner container gets no socket.
if ! command -v docker >/dev/null || ! docker compose version >/dev/null 2>&1; then
  apt-get update -qq
  apt-get install -y -qq docker.io docker-compose-v2 </dev/null
fi
# live-restore: a dockerd restart (package update, config change) leaves the
# runner container and its job running. Networks come from 198.18.0.0/15
# (benchmark range): Softnet picks the VM's own subnet from all of RFC1918,
# so Docker's default 172.17/16 could collide with the VM's gateway.
install -d /etc/docker
cat > /etc/docker/daemon.json.new <<'JSON'
{
  "live-restore": true,
  "bip": "198.18.0.1/24",
  "default-address-pools": [{"base": "198.18.64.0/18", "size": 24}],
  "log-driver": "json-file",
  "log-opts": {"max-size": "50m", "max-file": "3"}
}
JSON
cmp -s /etc/docker/daemon.json.new /etc/docker/daemon.json 2>/dev/null && rm /etc/docker/daemon.json.new ||
  { mv /etc/docker/daemon.json.new /etc/docker/daemon.json; systemctl restart docker 2>/dev/null || true; }
systemctl enable --now docker >/dev/null

# Security updates stay on, but never an automatic reboot mid-job.
printf 'Unattended-Upgrade::Automatic-Reboot "false";\n' > /etc/apt/apt.conf.d/52-no-auto-reboot

# Infra's runner project, pinned by commit and sha256 (dashpay/dash-selfhosted-image).
D=/opt/platform-runner
install -d -m 0755 "$D"
fetch() { # path sha dest
  curl -fsSL --retry 3 -o "$3.new" "https://raw.githubusercontent.com/dashpay/dash-selfhosted-image/$DSI_COMMIT/$1"
  echo "$2  $3.new" | sha256sum -c - >/dev/null || { echo "SHA256 mismatch for $1"; exit 1; }
  mv "$3.new" "$3"
}
fetch compose.yaml "$DSI_COMPOSE_SHA" "$D/compose.yaml"
fetch scripts/smoke-test.sh "$DSI_SMOKE_SHA" "$D/smoke-test.sh"
printf 'COMPOSE_PROJECT_NAME=platform-runner\nRUNNER_IMAGE=%s\n' "$RUNNER_IMAGE" > "$D/.env"
docker pull -q "$RUNNER_IMAGE"
# Running an already registered runner again after an image change is the
# operator's call (docker compose up -d); provisioning never restarts it.
# A compose network created before the address-pool change keeps its old
# subnet until the operator runs `docker compose down && docker compose up -d`.
net=$(docker network inspect platform-runner_default --format '{{(index .IPAM.Config 0).Subnet}}' 2>/dev/null || true)
case $net in ""|198.18.*) ;; *) echo "note: compose network still on $net; recreate it when the runner is idle" ;; esac
touch /var/lib/platformci-provisioned
sync
echo "provisioned: $(lsb_release -ds), $(docker --version), compose $(docker compose version --short), image $RUNNER_IMAGE"
echo "memory: $(free -g | awk '/^Mem:/{print $2" GiB"}'), swap: $(free -g | awk '/^Swap:/{print $2" GiB"}')"
echo "dns: $(resolvectl dns | awk '/Global/{print $2,$3}') ssh=$(systemctl is-active ssh 2>/dev/null || true) admin=$(passwd -S admin | awk '{print $2}')"
