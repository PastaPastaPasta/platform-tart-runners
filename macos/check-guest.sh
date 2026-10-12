#!/bin/bash
# platform-macos checks, run as root by `vmctl check macos` (bash 3.2).
# What the Swift jobs need, checked as the CI user in its GUI session.
set -uo pipefail
# `grep PATTERN >/dev/null`, never `cmd | grep -q`: grep -q exits at the first
# match, cmd can die of SIGPIPE, and pipefail turns the match into a miss.
CI=ci
bad=0
as_ci() { launchctl asuser "$(id -u $CI)" sudo -u $CI -H "$@"; }
ok() { echo "ok    $*"; }
fail() { echo "FAIL  $*"; bad=1; }

# This script runs under sudo, so check the agent process itself; every copy
# must be root. Not pgrep: it skips its own ancestors, and under tart exec the
# agent is one.
[ "$(ps -axo user=,args= | awk '$2 == "/Library/PlatformCI/tart-guest-agent" && / --run-rpc( |$)/ {print $1}' | sort -u)" = root ] &&
  ok "guest agent RPC runs as root (gated)" || fail "guest agent RPC is not the root daemon"
[ "$(stat -f %Su /dev/console)" = $CI ] && ok "GUI session: $CI" || fail "GUI session belongs to $(stat -f %Su /dev/console)"
id -Gn $CI | tr ' ' '\n' | grep -x admin >/dev/null && fail "$CI is an admin" || ok "$CI is not an admin"
sudo -l -U $CI 2>/dev/null | grep 'may run' >/dev/null && fail "$CI has sudo rights" || ok "$CI has no sudo"
for port in 22 5900; do
  lsof -nP -iTCP:$port -sTCP:LISTEN >/dev/null 2>&1 && fail "something listens on :$port (ssh / screen sharing)" || ok "nothing listens on :$port"
done
dscl . -authonly admin admin >/dev/null 2>&1 && fail "admin still has the image's default password" || ok "admin default password gone"
[ -e /etc/sudoers.d/admin-nopasswd ] && fail "admin still has passwordless sudo" || ok "admin has no passwordless sudo"
[ -f /var/db/platformci-provisioned ] && ok "provisioned" || fail "provisioning did not finish"

# The guest agent (tart exec, root) listens on AF_VSOCK port 8080 and the
# guest's own CID is reachable from inside, so every exec must pass the token
# gate. (vmctl check also proves from the host that a token-less exec fails.)
args=$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments' /Library/LaunchDaemons/org.cirruslabs.tart-guest-daemon.plist 2>/dev/null)
case $args in *--exec-wrapper*/Library/PlatformCI/exec-gate*) ok "agent RPC goes through the exec gate" ;; *) fail "agent RPC is not gated" ;; esac
[ "$(stat -f '%Su:%Sg %Lp' /var/db/platformci/exec-token 2>/dev/null)" = "root:wheel 600" ] && ok "exec token is root-only" || fail "exec token missing or readable"
as_ci test -r /var/db/platformci/exec-token && fail "ci can read the exec token" || ok "ci cannot read the exec token"
codesign -dv /Library/PlatformCI/exec-gate 2>&1 | grep 'flags=.*runtime' >/dev/null && ok "exec gate has the hardened runtime" || fail "exec gate lacks the hardened runtime"
launchctl print "gui/$(id -u $CI)" 2>/dev/null | grep 'org.cirruslabs.tart-guest-agent' >/dev/null && fail "an ungated per-session agent runs for ci" || ok "no per-session agent"
# No live vsock probe here: a local connect+close by an unprivileged user
# wedges the agent's RPC until the VM restarts (tart-guest-agent bug found
# 2026-10-09), so probing would take down operator access.
ok "dns: $(scutil --dns | awk '/nameserver\[[0-9]\]/{print $3}' | sort -u | tr '\n' ' ')"

v=$(as_ci xcodebuild -version 2>/dev/null | head -1)
case $v in "Xcode 2"[6-9]*) ok "$v" ;; *) fail "xcodebuild: ${v:-missing}" ;; esac
for f in cmake cbindgen gh; do
  p=$(as_ci /bin/zsh -lc "PATH=\$(cat ~/actions-runner/.path) command -v $f" 2>/dev/null)
  [ -n "$p" ] && ok "$f: $p" || fail "$f not on the runner PATH"
done
# Libraries (llvm is keg-only), so ask Homebrew rather than PATH.
as_ci /opt/homebrew/bin/brew list --formula gmp llvm gnupg protobuf >/dev/null 2>&1 &&
  ok "brew: gmp llvm gnupg protobuf (v4.x macOS Rust jobs)" || fail "brew: gmp, llvm, gnupg or protobuf missing"
v=$(as_ci /Users/$CI/.cargo/bin/cargo-nextest nextest --version 2>/dev/null | head -1)
[ -n "$v" ] && ok "$v" || fail "cargo-nextest missing from ~ci/.cargo/bin"
[ -x /Users/$CI/.cargo/bin/rustup ] || fail "rustup missing from ~ci/.cargo/bin"
for v in ${MAC_RUST_TOOLCHAINS:?set by vmctl}; do
  c=$(as_ci /Users/$CI/.cargo/bin/rustup component list --installed --toolchain "$v" 2>/dev/null | tr '\n' ' ')
  case $c in *rustfmt*clippy*|*clippy*rustfmt*) ok "rust $v: rustfmt, clippy" ;; *) fail "rust $v lacks rustfmt or clippy: ${c:-not installed}" ;; esac
done
as_ci security default-keychain 2>/dev/null | grep login.keychain >/dev/null && ok "login keychain" || fail "no default login keychain"

# Same choice as packages/swift-sdk/scripts/select_simulator.py: an available
# iPhone on the newest iOS runtime.
udid=$(as_ci xcrun simctl list devices available --json | python3 -c '
import json, sys
d = json.load(sys.stdin)["devices"]
ios = sorted((k for k in d if ".SimRuntime.iOS-" in k and d[k]),
             key=lambda k: [int(x) for x in k.rsplit("iOS-", 1)[1].split("-")])
phones = [x for x in d[ios[-1]] if x["name"].startswith("iPhone")] if ios else []
print(ios[-1].rsplit(".", 1)[1] + " " + phones[0]["name"] + " " + phones[0]["udid"] if phones else "")')
if [ -n "$udid" ]; then
  ok "simulator: ${udid% *}"
  # Boot a throwaway clone to prove the simulator actually runs in this VM.
  set -- $udid; dev=${!#}
  clone=$(as_ci xcrun simctl clone "$dev" t2-check 2>/dev/null)
  if [ -n "$clone" ] && as_ci xcrun simctl bootstatus "$clone" -b >/dev/null 2>&1; then ok "simulator boots"; else fail "simulator did not boot"; fi
  [ -n "$clone" ] && { as_ci xcrun simctl shutdown "$clone" >/dev/null 2>&1; as_ci xcrun simctl delete "$clone" >/dev/null 2>&1; }
else
  fail "no available iPhone on the newest iOS runtime"
fi

svc=$(launchctl print "gui/$(id -u $CI)" 2>/dev/null | awk '/actions\.runner\./{print $NF; exit}')
[ -n "$svc" ] && ok "runner service: $svc" || echo "info  runner service not installed (not registered yet)"
ok "disk: $(df -h / | awk 'END{print $4" free of "$2}')"
[ $bad = 0 ] && echo "CHECK PASS" || echo "CHECK FAIL"
exit $bad
