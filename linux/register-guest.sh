#!/bin/bash
# Register or unregister the platform-linux runner, run as root by vmctl.
# Prepended by vmctl: ACTION TOKEN RUNNER_IMAGE and, for register,
# RUNNER_URL RUNNER_NAME RUNNER_LABELS RUNNER_GROUP.
# Uses infra's entrypoint exactly as documented: a short-lived token file
# readable by uid 1001, mounted read-only, removed afterwards.
set -euo pipefail
[ -f /var/lib/platformci-provisioned ] || { echo "run vmctl provision linux first"; exit 1; }
cd /opt/platform-runner
tok=$(mktemp -d)
trap 'rm -rf "$tok"' EXIT
printf '%s' "$TOKEN" > "$tok/token"; unset TOKEN
chown -R 1001:1001 "$tok"; chmod 0700 "$tok"; chmod 0400 "$tok/token"
if [ "$ACTION" = register ]; then
  docker compose run --rm -T -e RUNNER_URL="$RUNNER_URL" -e RUNNER_NAME="$RUNNER_NAME" \
    -e RUNNER_GROUP="$RUNNER_GROUP" -e RUNNER_LABELS="$RUNNER_LABELS" \
    -v "$tok/token:/run/secrets/runner-registration-token:ro" runner register </dev/null
  docker compose up -d
  sleep 5
  docker compose ps --format '{{.Name}} {{.State}} {{.Status}}'
else
  docker compose stop -t 120 runner >/dev/null 2>&1 || true
  docker compose run --rm -T -v "$tok/token:/run/secrets/runner-removal-token:ro" runner \
    bash -c 'cd /runner && ./config.sh remove --token "$(cat /run/secrets/runner-removal-token)"' </dev/null
  docker compose down >/dev/null
  # Registration state only; the work volume (target/ caches) is kept.
  docker volume rm platform-runner_registration >/dev/null
  echo "unregistered; work volume kept"
fi
