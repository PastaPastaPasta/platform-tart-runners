#!/bin/bash
# platform-macos guest setup, run as root by `vmctl provision macos` (bash 3.2).
# Prepended by vmctl: PHASE (1 or 2), and for phase 1 MAC_RUNNER_VERSION
# MAC_RUNNER_SHA MAC_AGENT_URL MAC_AGENT_SHA RUSTUP_URL RUSTUP_SHA MAC_RUST_TOOLCHAINS
# MAC_NEXTEST_URL MAC_NEXTEST_SHA EXEC_TOKEN GATE_SRC (macos/exec-gate.c).
#
# Phase 1 runs through Cirrus's stock guest agent (as admin, passwordless sudo):
#   DNS, the non-admin CI user `ci` with GUI auto-login, Homebrew tools, the
#   Actions runner, and the guest agent's exec RPC moved to a root LaunchDaemon.
#   vmctl then reboots the guest.
# Phase 2 runs through that root RPC: SSH off, admin password randomised,
#   ci's screen/sleep settings and simulator device set.
# Idempotent. The image already symlinks /Users/runner -> /Users/admin, hence `ci`.
# Root never writes to paths under /Users/ci (a job running as ci could have
# replaced them with symlinks); those writes run as ci.
set -euo pipefail
CI=ci
AGENT_DAEMON=/Library/LaunchDaemons/org.cirruslabs.tart-guest-daemon.plist
AGENT_SESSION=/Library/LaunchAgents/org.cirruslabs.tart-guest-agent.plist
BREW=/opt/homebrew/bin/brew

as_ci() { launchctl asuser "$(id -u $CI)" sudo -u $CI -H "$@"; }

phase1() {
  # DNS: Softnet blocks the Mac's gateway, which is also the DHCP resolver.
  networksetup -listallnetworkservices | tail -n +2 | sed 's/^\*//' | while IFS= read -r svc; do
    networksetup -setdnsservers "$svc" 1.1.1.1 9.9.9.9
  done

  # Non-admin CI user that owns the GUI session (XCUITest needs WindowServer).
  if ! id $CI >/dev/null 2>&1; then
    sysadminctl -addUser $CI -fullName "CI runner" -password "$(openssl rand -base64 24)" \
      -home /Users/$CI -shell /bin/zsh 2>/dev/null
    createhomedir -c -u $CI >/dev/null
  fi
  dseditgroup -o edit -d $CI -t user admin 2>/dev/null || true
  if [ "$(defaults read /Library/Preferences/com.apple.loginwindow autoLoginUser 2>/dev/null)" != $CI ]; then
    # Auto-login needs the password in /etc/kcpassword (XOR-obfuscated), so set a
    # fresh random one; nothing else ever uses it.
    pw=$(openssl rand -base64 24)
    dscl . -passwd /Users/$CI "$pw"
    printf '%s' "$pw" | python3 -c '
import sys
key = [0x7D, 0x89, 0x52, 0x23, 0xD2, 0xBC, 0xDD, 0xEA, 0xA3, 0xB9, 0x1F]
b = bytearray(sys.stdin.buffer.read()) + b"\0"
b += bytes((-len(b)) % 12)
sys.stdout.buffer.write(bytes(c ^ key[i % len(key)] for i, c in enumerate(b)))' > /etc/kcpassword
    unset pw
    chown root:wheel /etc/kcpassword; chmod 0600 /etc/kcpassword
    defaults write /Library/Preferences/com.apple.loginwindow autoLoginUser $CI
  fi
  # Simulator tests launch and debug processes without an authorisation prompt.
  DevToolsSecurity -enable >/dev/null
  dseditgroup -o edit -a $CI -t user _developer

  # Tools the jobs expect preinstalled (Homebrew is owned by admin, so CI jobs
  # can't change it): cmake, cbindgen and gh for the Swift jobs; gmp, llvm,
  # gnupg and protobuf for the macOS Rust jobs on v4.x branches
  # (platform-internal's default branch). Those `brew install` the first three
  # when missing, and take protoc from PATH: their Rust action installs it on
  # Linux only. The Swift jobs install their own protoc.
  for f in cmake cbindgen gh gmp llvm gnupg protobuf; do
    sudo -u admin -H "$BREW" list --formula "$f" >/dev/null 2>&1 ||
      sudo -u admin -H env HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1 "$BREW" install -q "$f"
  done

  # Actions runner for ci (registered later by `vmctl register macos`).
  R=/Users/$CI/actions-runner
  if [ ! -x "$R/run.sh" ]; then
    # Downloaded, verified and unpacked by ci itself (root's temp dir is
    # private, and root doesn't write under /Users/ci).
    sudo -u $CI -H /bin/bash -c 'set -euo pipefail
      t=$(mktemp -d); trap "rm -rf \"$t\"" EXIT
      curl -fsSL --retry 3 -o "$t/runner.tgz" "$3"
      echo "$2  $t/runner.tgz" | shasum -a 256 -c - >/dev/null || { echo "runner SHA256 mismatch"; exit 1; }
      mkdir -p "$1"; tar -xzf "$t/runner.tgz" -C "$1"' sh "$R" "$MAC_RUNNER_SHA" \
      "https://github.com/actions/runner/releases/download/v$MAC_RUNNER_VERSION/actions-runner-osx-arm64-$MAC_RUNNER_VERSION.tar.gz"
  fi
  # As ci: rustup, the v4.x toolchains with rustfmt and clippy, and
  # cargo-nextest. Jobs reuse an installed toolchain and keep its components
  # (see versions.env).
  sudo -u $CI -H /bin/bash -c 'set -euo pipefail
    t=$(mktemp -d); trap "rm -rf \"$t\"" EXIT
    if [ ! -x ~/.cargo/bin/rustup ]; then
      curl -fsSL --retry 3 -o "$t/rustup-init" "$1"
      echo "$2  $t/rustup-init" | shasum -a 256 -c - >/dev/null || { echo "rustup-init SHA256 mismatch"; exit 1; }
      chmod +x "$t/rustup-init"; "$t/rustup-init" -y --no-modify-path --profile minimal --default-toolchain none >/dev/null
    fi
    for v in $3; do
      ~/.cargo/bin/rustup toolchain install "$v" --profile minimal --no-self-update \
        --component rustfmt --component clippy --component llvm-tools >/dev/null
      # A toolchain a job already installed keeps its own component set.
      ~/.cargo/bin/rustup component add --toolchain "$v" rustfmt clippy llvm-tools >/dev/null
    done
    curl -fsSL --retry 3 -o "$t/nextest.tgz" "$4"
    echo "$5  $t/nextest.tgz" | shasum -a 256 -c - >/dev/null || { echo "cargo-nextest SHA256 mismatch"; exit 1; }
    tar -xzf "$t/nextest.tgz" -C ~/.cargo/bin cargo-nextest' \
    sh "$RUSTUP_URL" "$RUSTUP_SHA" "$MAC_RUST_TOOLCHAINS" "$MAC_NEXTEST_URL" "$MAC_NEXTEST_SHA"

  sudo -u $CI sh -c 'printf "%s\n" "/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin" > "$1/.path"
    printf "LANG=en_US.UTF-8\nHOMEBREW_NO_AUTO_UPDATE=1\n" > "$1/.env"' sh "$R"

  # Quiet, predictable guest: no Spotlight indexing, no automatic OS updates.
  mdutil -a -i off >/dev/null 2>&1 || true
  softwareupdate --schedule off >/dev/null 2>&1 || true

  # `tart exec` is served by the agent's RPC. Stock images run it in the
  # auto-login user's session; move it to the root daemon so the operator keeps
  # root access while the GUI session belongs to ci. The RPC is unauthenticated
  # and reachable from inside the guest over vsock, so every exec goes through
  # the token gate (exec-gate.c). Takes effect on reboot.
  # --exec-wrapper needs tart-guest-agent >= 0.15.0 (2026-09-23); older agents
  # exit on the unknown flag, which locks the operator out of the guest. The
  # image ships 0.14.x in admin's Homebrew prefix, so install the pinned
  # release root-owned and refuse to touch the daemon plist unless it has the flag.
  install -d -m 0755 -o root -g wheel /Library/PlatformCI
  AGENT=/Library/PlatformCI/tart-guest-agent
  a=$(mktemp -d)
  curl -fsSL --retry 3 -o "$a/agent.tgz" "$MAC_AGENT_URL"
  echo "$MAC_AGENT_SHA  $a/agent.tgz" | shasum -a 256 -c - >/dev/null || { echo "agent SHA256 mismatch"; exit 1; }
  tar -xzf "$a/agent.tgz" -C "$a" tart-guest-agent
  codesign --verify --strict -R='anchor apple generic and certificate leaf[subject.OU] = "9M2P8L4D89"' "$a/tart-guest-agent" ||
    { echo "agent is not signed by Cirrus Labs"; exit 1; }
  install -m 0755 -o root -g wheel "$a/tart-guest-agent" "$AGENT.new"; mv -f "$AGENT.new" "$AGENT"
  rm -rf "$a"
  "$AGENT" --help 2>&1 | grep -- --exec-wrapper >/dev/null ||
    { echo "$("$AGENT" --version 2>&1) has no --exec-wrapper; not gating (daemon plist untouched)"; exit 1; }
  install -d -m 0700 -o root -g wheel /var/db/platformci
  ( umask 077; printf '%s\n' "$EXEC_TOKEN" > /var/db/platformci/exec-token.new )
  mv -f /var/db/platformci/exec-token.new /var/db/platformci/exec-token
  g=$(mktemp -d)
  printf '%s\n' "$GATE_SRC" > "$g/exec-gate.c"
  # __RESTRICT segment: dyld treats the gate as restricted and ignores
  # DYLD_* and similar variables from the (caller-controlled) environment.
  xcrun clang -Wall -Wextra -O2 -Wl,-sectcreate,__RESTRICT,__restrict,/dev/null -o "$g/exec-gate" "$g/exec-gate.c"
  codesign -f -s - -o runtime --identifier org.dashpay.platformci.exec-gate "$g/exec-gate"
  install -m 0755 -o root -g wheel "$g/exec-gate" /Library/PlatformCI/exec-gate.new
  rm -rf "$g"
  # Prove the gate before the agent depends on it: the token passes, nothing
  # else does. Only then point the daemon at it.
  printf '%s\n' "$EXEC_TOKEN" | /Library/PlatformCI/exec-gate.new /usr/bin/true ||
    { echo "exec gate rejects the token; daemon plist untouched"; exit 1; }
  if /Library/PlatformCI/exec-gate.new /usr/bin/true </dev/null 2>/dev/null; then
    echo "exec gate accepts no token; daemon plist untouched"; exit 1
  fi
  mv -f /Library/PlatformCI/exec-gate.new /Library/PlatformCI/exec-gate
  "$AGENT" --run-rpc --exec-wrapper /Library/PlatformCI/exec-gate --help >/dev/null 2>&1 ||
    { echo "agent rejects the gated command line; daemon plist untouched"; exit 1; }
  /usr/libexec/PlistBuddy -c 'Delete :ProgramArguments' -c 'Add :ProgramArguments array' \
    -c "Add :ProgramArguments:0 string $AGENT" \
    -c 'Add :ProgramArguments:1 string --run-daemon' -c 'Add :ProgramArguments:2 string --run-rpc' \
    -c 'Add :ProgramArguments:3 string --exec-wrapper' -c 'Add :ProgramArguments:4 string /Library/PlatformCI/exec-gate' \
    "$AGENT_DAEMON"
  plutil -lint "$AGENT_DAEMON" >/dev/null
  if [ -f "$AGENT_SESSION" ]; then
    install -d -m 0700 /var/root/disabled-launchagents
    mv "$AGENT_SESSION" /var/root/disabled-launchagents/
  fi
  sync
  echo "phase 1 done: ci user, auto-login, brew tools, runner $MAC_RUNNER_VERSION, agent RPC -> gated root daemon"
}

phase2() {
  [ "$(id -u)" = 0 ] || { echo "phase 2 must run as root"; exit 1; }
  # Softnet lets the Mac connect in: no SSH, and admin's well-known password is gone.
  for svc in com.openssh.sshd com.apple.screensharing; do
    launchctl disable system/$svc
    launchctl bootout system/$svc 2>/dev/null || true
  done
  # admin holds a SecureToken, so even root must give the old password; it is
  # still the image's well-known one until this runs once.
  if dscl . -authonly admin admin >/dev/null 2>&1; then
    dscl . -passwd /Users/admin admin "$(openssl rand -base64 24)"
  fi
  # exec now runs as root, so admin needs no sudo rights at all.
  rm -f /etc/sudoers.d/admin-nopasswd

  # Wait for ci's auto-login session.
  for _ in $(seq 60); do [ "$(stat -f %Su /dev/console)" = $CI ] && break; sleep 5; done
  [ "$(stat -f %Su /dev/console)" = $CI ] || { echo "ci is not logged in to the GUI"; exit 1; }

  pmset -a sleep 0 displaysleep 0 disksleep 0 >/dev/null
  as_ci defaults -currentHost write com.apple.screensaver idleTime 0
  as_ci defaults write com.apple.screensaver askForPassword -int 0

  # The image's Xcode first-launch state lives in admin's home; ci needs the
  # SDK<->runtime index or xcodebuild lists no simulator destinations.
  m=Library/Developer/Xcode/SDKToSimulatorIndexMapping.plist
  if [ -f "/Users/admin/$m" ]; then
    sudo -u $CI -H sh -c '[ -f "$HOME/$1" ] || { mkdir -p "$HOME/$(dirname "$1")" && cat > "$HOME/$1"; }' sh "$m" < "/Users/admin/$m"
  fi
  # First simctl call creates ci's default device set (one device per type and runtime).
  as_ci xcrun simctl list devices available >/dev/null
  touch /var/db/platformci-provisioned
  sync
  echo "phase 2 done: ssh=$(launchctl print-disabled system | grep -c '"com.openssh.sshd" => disabled') disabled, console=$(stat -f %Su /dev/console)"
}

case ${PHASE:-} in
  1) phase1 ;;
  2) phase2 ;;
  *) echo "PHASE must be 1 or 2"; exit 1 ;;
esac
