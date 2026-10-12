#!/bin/bash
# Register or unregister the platform-macos runner, run as root by vmctl (bash 3.2).
# Prepended by vmctl: ACTION TOKEN and, for register,
# RUNNER_URL RUNNER_NAME RUNNER_LABELS RUNNER_GROUP.
# The runner runs as a LaunchAgent of ci, inside ci's GUI session.
set -euo pipefail
[ -f /var/db/platformci-provisioned ] || { echo "run vmctl provision macos first"; exit 1; }
CI=ci
R=/Users/$CI/actions-runner
as_ci() { launchctl asuser "$(id -u $CI)" sudo -u $CI -H "$@"; }
cd "$R"
if [ "$ACTION" = register ]; then
  [ ! -f .runner ] || { echo "already registered; unregister first"; exit 1; }
  # The token reaches config.sh through a 0400 file and the environment
  # (ACTIONS_RUNNER_INPUT_TOKEN), never a command line visible in ps.
  tok=$(mktemp -d /private/tmp/platformci-token.XXXXXX); trap 'rm -rf "$tok"' EXIT
  printf '%s' "$TOKEN" > "$tok/token"; unset TOKEN
  chown -R $CI "$tok"; chmod 0700 "$tok"; chmod 0400 "$tok/token"
  as_ci sh -c 'ACTIONS_RUNNER_INPUT_TOKEN=$(cat "$1") exec ./config.sh --unattended --url "$2" --name "$3" \
    --runnergroup "$4" --labels "$5" --work _work' sh "$tok/token" "$RUNNER_URL" "$RUNNER_NAME" "$RUNNER_GROUP" "$RUNNER_LABELS"
  as_ci ./svc.sh install
  as_ci ./svc.sh start
  sleep 5
  as_ci ./svc.sh status | grep -i -E 'status|started|running' || true
else
  as_ci ./svc.sh stop >/dev/null 2>&1 || true
  as_ci ./svc.sh uninstall >/dev/null 2>&1 || true
  tok=$(mktemp -d /private/tmp/platformci-token.XXXXXX); trap 'rm -rf "$tok"' EXIT
  printf '%s' "$TOKEN" > "$tok/token"; unset TOKEN
  chown -R $CI "$tok"; chmod 0700 "$tok"; chmod 0400 "$tok/token"
  as_ci sh -c 'ACTIONS_RUNNER_INPUT_TOKEN=$(cat "$1") exec ./config.sh remove' sh "$tok/token"
  echo "unregistered"
fi
