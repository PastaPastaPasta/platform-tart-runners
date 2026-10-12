#!/bin/bash
# platform-linux contract checks, run as root by `vmctl check linux`.
# Infra's own smoke test (verify --confined, runner binaries, fails closed when
# unregistered) against the pinned digest, plus the compose project's state.
set -euo pipefail
cd /opt/platform-runner
bash smoke-test.sh "$RUNNER_IMAGE" </dev/null
# The guest agent (tart exec) listens on AF_VSOCK port 8080 as admin. A job
# container must not be able to open a vsock socket at all (Docker's default
# seccomp profile denies AF_VSOCK).
if docker run --rm --init --user 1001:1001 --cap-drop ALL --security-opt no-new-privileges=true \
     --network none "$RUNNER_IMAGE" python3 -c 'import socket; socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)' </dev/null 2>/dev/null; then
  echo "FAIL  job container can open AF_VSOCK sockets"; exit 1
fi
echo "vsock from job container: denied"
docker compose config --format json | python3 -c '
import json, sys
s = json.load(sys.stdin)["services"]["runner"]
bad = []
if s.get("user") != "1001:1001": bad.append("user")
if s.get("cap_drop") != ["ALL"]: bad.append("cap_drop")
if "no-new-privileges:true" not in s.get("security_opt", []): bad.append("no-new-privileges")
if s.get("privileged") or s.get("devices"): bad.append("privileged/devices")
if any("docker.sock" in str(v) for v in s.get("volumes", [])): bad.append("docker socket")
print("compose contract:", "FAIL " + ",".join(bad) if bad else "ok")
sys.exit(1 if bad else 0)'
echo "runner container: $(docker compose ps --format '{{.State}} {{.Status}}' runner 2>/dev/null || echo none)"
df -h / | tail -1
