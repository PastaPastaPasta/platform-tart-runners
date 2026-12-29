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

# The image's runner is pinned and its self-update is off, but GitHub stops giving
# jobs to a runner a few months after its successor (2.337.0 died on 2026-12-25).
# So the runner comes from runner/current, which this timer keeps up to date.
cat > /usr/local/sbin/platform-runner-update <<'UPDATE'
#!/usr/bin/env python3
"""Move the runner container to the newest GitHub Actions runner that is MIN_AGE_DAYS old.

Restarts it only while no job runs, and goes back if the new runner doesn't start listening.
"""
import datetime, hashlib, json, os, pathlib, re, shutil, subprocess, sys, time, urllib.request

HOME = pathlib.Path("/opt/platform-runner")
DIR, CURRENT = HOME / "runner", HOME / "runner/current"
TRYING = DIR / "trying"  # while an update is unproven: the version to go back to
FAILED = DIR / "failed"  # a version that didn't start, not tried again for a day
MIN_AGE = datetime.timedelta(days=int(os.environ.get("MIN_AGE_DAYS", 14)))


def key(version):
    return [int(part) for part in version.split(".")]


def run(*args, **kwargs):
    return subprocess.run(args, cwd=HOME, check=True, capture_output=True, text=True, timeout=600, **kwargs).stdout


def newest():
    url = "https://api.github.com/repos/actions/runner/releases?per_page=20"
    found = []
    for release in json.load(urllib.request.urlopen(url, timeout=30)):
        version = release["tag_name"].removeprefix("v")
        age = datetime.datetime.now(datetime.timezone.utc) - datetime.datetime.fromisoformat(release["published_at"])
        if release["draft"] or release["prerelease"] or age < MIN_AGE or not re.fullmatch(r"\d+\.\d+\.\d+", version):
            continue
        for asset in release["assets"]:
            digest = asset.get("digest") or ""
            if asset["name"] == f"actions-runner-linux-arm64-{version}.tar.gz" and digest.startswith("sha256:"):
                found.append((key(version), version, digest.removeprefix("sha256:")))
    return max(found)[1:]


def install(version, digest):
    new = DIR / "new"
    shutil.rmtree(new, ignore_errors=True)
    (new / "tree").mkdir(parents=True)
    name = f"actions-runner-linux-arm64-{version}.tar.gz"
    with urllib.request.urlopen(f"https://github.com/actions/runner/releases/download/v{version}/{name}",
                                timeout=60) as response, open(new / name, "wb") as file:
        shutil.copyfileobj(response, file)
    if hashlib.sha256((new / name).read_bytes()).hexdigest() != digest:
        sys.exit(f"{name} does not match GitHub's SHA-256")
    run("tar", "-xzf", str(new / name), "-C", str(new / "tree"), "--no-same-owner")
    (new / "tree").chmod(0o755)
    run("sync", "-f", str(new / "tree"))
    (new / "tree").rename(DIR / version)
    shutil.rmtree(new)


def point(version):
    link = DIR / "current.new"
    link.unlink(missing_ok=True)
    link.symlink_to(version)
    link.replace(CURRENT)


def busy():
    return "Runner.Worker" in run("docker", "compose", "top", "runner")


def restart():
    """True once the recreated runner listens for jobs. If the old one didn't close its
    session with GitHub, the new one gets conflicts for a few minutes first."""
    try:
        run("docker", "compose", "up", "-d", "--force-recreate", "runner")
        for _ in range(120):
            time.sleep(5)
            if "Listening for Jobs" in run("docker", "compose", "logs", "--no-log-prefix", "runner"):
                time.sleep(10)  # GitHub refuses a deprecated version right after this line
                return "is deprecated" not in run("docker", "compose", "logs", "--no-log-prefix", "runner")
    except subprocess.SubprocessError as error:
        print(f"{error}: {getattr(error, 'stderr', '')}")
    return False


def go_back():
    """Undo an unproven update; TRYING stays until the old runner listens, so a later run finishes this."""
    old = TRYING.read_text()
    point(old)
    if restart():
        TRYING.unlink()
        return f"back to {old}"
    return f"{old} did not start either; trying again in an hour"


DIR.mkdir(exist_ok=True)
if TRYING.exists():  # a reboot or a failed step cut the last update short
    if busy():  # perhaps still on the old container, so this proves nothing
        sys.exit(print("an unfinished update waits for the current job"))
    print(f"unfinished update: {go_back()}")
    if not TRYING.exists():
        sys.exit(1)
stuck = TRYING.exists()  # the old version doesn't work any more either: only a newer one can help
version, digest = newest()
old = os.readlink(CURRENT) if CURRENT.is_symlink() else None
failed = FAILED.exists() and FAILED.read_text() == version and time.time() - FAILED.stat().st_mtime < 86400
if failed or (old and key(version) <= key(old)):
    sys.exit()
if not (DIR / version).exists():
    install(version, digest)
if not stuck and (not old or not run("docker", "compose", "ps", "-q", "--status", "running", "--status", "restarting",
                      "runner")):
    point(version)  # nothing runs yet; the operator starts it
    sys.exit(print(f"runner {version} is ready"))
if busy():
    sys.exit(print(f"runner {version} waits for the current job"))
marker = DIR / "trying.new"  # renamed into place, so it is never there half-written
marker.write_text(old)
run("sync", "-f", str(marker))
marker.replace(TRYING)
point(version)
if restart():
    TRYING.unlink()
    print(f"runner {old} -> {version}")
    for path in DIR.iterdir():
        if path.is_dir() and not path.is_symlink() and path.name not in (version, old):
            shutil.rmtree(path)
else:
    FAILED.write_text(version)
    sys.exit(f"runner {version} did not start; {go_back()}")
UPDATE
chmod 0755 /usr/local/sbin/platform-runner-update
cat > /etc/systemd/system/platform-runner-update.service <<'UNIT'
[Unit]
Description=Keep the GitHub Actions runner current
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/platform-runner-update
UNIT
cat > /etc/systemd/system/platform-runner-update.timer <<'UNIT'
[Unit]
Description=Look for a newer GitHub Actions runner every hour

[Timer]
OnBootSec=10min
OnUnitActiveSec=1h
RandomizedDelaySec=5min

[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload
[ -L "$D/runner/current" ] || /usr/local/sbin/platform-runner-update
if [ ! -e "$D/compose.override.yaml" ]; then
  # RUNNER_MANUALLY_TRAP_SIG: run.sh passes a stop on, so the runner closes its GitHub session.
  cat > "$D/compose.override.yaml" <<'YAML'
services:
  runner:
    environment:
      RUNNER_MANUALLY_TRAP_SIG: '1'
    volumes:
      - ./runner/current:/opt/actions-runner:ro
YAML
  echo "note: if the runner is already running, run 'docker compose up -d' in $D while it is idle"
fi
if grep -qE '^ *- \./runner/current:/opt/actions-runner:ro$' "$D/compose.override.yaml"; then
  systemctl enable --now platform-runner-update.timer
else
  systemctl disable --now platform-runner-update.timer 2>/dev/null || true
  echo "note: runner updates are off: $D/compose.override.yaml needs the volume ./runner/current:/opt/actions-runner:ro and RUNNER_MANUALLY_TRAP_SIG=1; then provision again"
fi
touch /var/lib/platformci-provisioned
sync
echo "provisioned: $(lsb_release -ds), $(docker --version), compose $(docker compose version --short), image $RUNNER_IMAGE"
echo "memory: $(free -g | awk '/^Mem:/{print $2" GiB"}'), swap: $(free -g | awk '/^Swap:/{print $2" GiB"}')"
echo "dns: $(resolvectl dns | awk '/Global/{print $2,$3}') ssh=$(systemctl is-active ssh 2>/dev/null || true) admin=$(passwd -S admin | awk '{print $2}')"
