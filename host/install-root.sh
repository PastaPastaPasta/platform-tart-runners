#!/bin/bash
# Root setup for the platform Tart runners on one Mac.
#   sudo bash host/install-root.sh install          # account, Tart, Softnet, vm-run, launchd plists (nothing started)
#   sudo bash host/install-root.sh enable  linux|macos   # start a VM under launchd (after it was created)
#   sudo bash host/install-root.sh disable linux|macos   # graceful stop, unload, stay off across reboots
#   sudo bash host/install-root.sh reload  linux|macos   # pick up a rewritten plist
#   sudo bash host/install-root.sh status
# Reads host.env and versions.env from the repo root. Safe to re-run.
# Never touches the existing runners, githubrunner, or Colima.
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "run with sudo"; exit 1; }
root=$(cd "$(dirname "$0")/.." && pwd); self=$root/host/install-root.sh
# Commands below run as the VM account, which can't read the operator's
# home; from there every one of them warns that getcwd failed.
cd /
[ -f "$root/host.env" ] || { echo "missing $root/host.env (copy host.env.example)"; exit 1; }
# shellcheck disable=SC1091
. "$root/versions.env"; . "$root/host.env"
U=$ACCOUNT
H=/Users/$U
TART_TEAM=9M2P8L4D89          # Cirrus Labs, Inc. Developer ID (tart.app's signer)
step() { echo "== $*"; }
# Root never follows a symlink planted in a path the account controls.
no_link() { for p in "$@"; do [ ! -L "$p" ] || { echo "refusing: $p is a symlink"; exit 1; }; done; }

plist_path() { echo "/Library/LaunchDaemons/org.dashpay.platformci.$1.plist"; }
vm_name() { echo "platform-$1"; }
check_kind() { case ${1:-} in linux|macos) ;; *) echo "kind must be linux or macos"; exit 1;; esac; }

write_plist() { # kind
  local kind=$1 vm; vm=$(vm_name "$1")
  cat > "$(plist_path "$kind").new" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>org.dashpay.platformci.$kind</string>
  <key>UserName</key><string>$U</string>
  <!-- vm-run is launchd's program on purpose: it holds Full Disk Access for
       TART_HOME and shuts the guest down cleanly on SIGTERM. -->
  <key>ProgramArguments</key>
  <array>
    <string>$OPT/bin/vm-run</string>
    <string>$vm</string>
    <string>--no-graphics</string>
    <string>--net-softnet-block=$SOFTNET_BLOCK${EXTRA_BLOCK:+,${EXTRA_BLOCK}}</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>HOME</key><string>$H</string>
    <key>TART_HOME</key><string>$TART_HOME</string>
    <key>PATH</key><string>$OPT/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
    <key>TART_NO_AUTO_PRUNE</key><string>1</string>
  </dict>
  <!-- A security session of its own, so the account's login keychain (which
       holds the macOS guests' Virtualization host key) is usable. -->
  <key>SessionCreate</key><true/>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>60</integer>
  <key>ExitTimeOut</key><integer>120</integer>
  <!-- Not Background: the guest's vCPUs run in Virtualization.framework's own
       XPC process at normal priority either way, so Background only slowed
       vm-run's graceful stop and softnet's packet path. Nothing here can lift
       launchd's Background clamp later, not even the process itself. -->
  <key>ProcessType</key><string>Standard</string>
  <key>StandardOutPath</key><string>$LOGS/$kind.log</string>
  <key>StandardErrorPath</key><string>$LOGS/$kind.log</string>
</dict>
</plist>
EOF
  plutil -lint "$(plist_path "$kind").new" >/dev/null
  chown root:wheel "$(plist_path "$kind").new"; chmod 0644 "$(plist_path "$kind").new"
  mv -f "$(plist_path "$kind").new" "$(plist_path "$kind")"
}

fetch() { # url sha dest
  curl -fsSL --retry 3 -o "$3" "$1"
  echo "$2  $3" | shasum -a 256 -c - >/dev/null || { echo "SHA256 mismatch for $1"; exit 1; }
}

do_install() {
  tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
  # Some failures (security(1), launchctl) print nothing; say where it stopped.
  set -E
  trap 'echo "install FAILED at install-root.sh line $LINENO; the launchd plists are only written in step 5/5" >&2' ERR
  step "1/5 account $U (hidden, non-admin)"
  if ! id "$U" >/dev/null 2>&1; then
    uids=$(dscl . -list /Users UniqueID | awk '{print $2}')
    printf '%s\n' "$uids" | grep -x "$ACCOUNT_UID" >/dev/null && { echo "uid $ACCOUNT_UID is taken"; exit 1; }
    sysadminctl -addUser "$U" -fullName "platform CI VMs" -UID "$ACCOUNT_UID" \
      -password "$(openssl rand -base64 32)" -home "$H" -shell /bin/zsh
    createhomedir -c -u "$U" >/dev/null 2>&1 || true
  fi
  [ "$(id -u "$U")" = "$ACCOUNT_UID" ] || { echo "account $U exists with another uid"; exit 1; }
  dscl . -create "/Users/$U" IsHidden 1
  dseditgroup -o edit -d "$U" -t user admin 2>/dev/null || true
  # Own group: only $U may run the setuid Softnet (staff includes every user).
  dscl . -read "/Groups/$U" >/dev/null 2>&1 || dseditgroup -o create -r "platform CI VMs" "$U"
  dseditgroup -o edit -a "$U" -t user "$U"
  if [ -n "${OPERATOR_KEY:-}" ]; then
    if dscl . -read /Groups/com.apple.access_ssh >/dev/null 2>&1; then
      dseditgroup -o edit -a "$U" -t user com.apple.access_ssh
    fi
    no_link "$H/.ssh" "$H/.ssh/authorized_keys"
    [ -d "$H/.ssh" ] || install -d -m 0700 -o "$U" -g staff "$H/.ssh"
    printf '%s\n' "$OPERATOR_KEY" > "$tmp/authorized_keys"
    install -m 0600 -o "$U" -g staff "$tmp/authorized_keys" "$H/.ssh/authorized_keys"
  fi
  id "$U"

  step "2/5 directories"
  # TART_HOME's parent is root-owned (created if missing, never re-owned if it
  # is a pre-existing shared directory), so $U can't swap TART_HOME for a link.
  parent=$(dirname "$TART_HOME")
  no_link "$parent" "$TART_HOME" "$LOGS"
  if [ ! -d "$parent" ]; then install -d -m 0755 -o root -g wheel "$parent"
  elif [ "$(stat -f %u "$parent")" = "$ACCOUNT_UID" ]; then chown root:wheel "$parent"; chmod 0755 "$parent"; fi
  [ -d "$TART_HOME" ] || install -d -m 0700 -o "$U" -g staff "$TART_HOME"
  chown -h "$U:staff" "$TART_HOME"; chmod 0700 "$TART_HOME"
  # Logs: root-owned directory, files owned by $U (launchd opens them).
  install -d -m 0755 -o root -g wheel "$LOGS"
  for k in linux macos; do
    no_link "$LOGS/$k.log"; touch "$LOGS/$k.log"; chown "$U:staff" "$LOGS/$k.log"; chmod 0640 "$LOGS/$k.log"
  done
  install -d -m 0755 -o root -g wheel "$OPT" "$OPT/bin" "$OPT/share"

  step "3/5 pinned Tart + Softnet -> $OPT"
  fetch "$TART_URL" "$TART_SHA" "$tmp/tart.tgz"
  fetch "$SOFTNET_URL" "$SOFTNET_SHA" "$tmp/softnet.tgz"
  mkdir "$tmp/t" "$tmp/s"
  tar --no-same-owner -xzf "$tmp/tart.tgz" -C "$tmp/t"
  tar --no-same-owner -xzf "$tmp/softnet.tgz" -C "$tmp/s"
  codesign --verify --strict -R="anchor apple generic and certificate leaf[subject.OU] = \"$TART_TEAM\"" "$tmp/t/tart.app" ||
    { echo "tart.app is not signed by Cirrus Labs ($TART_TEAM)"; exit 1; }
  # Stage, then rename: macOS kills signed binaries modified in place.
  rm -rf "$OPT/tart.app.new"; cp -R "$tmp/t/tart.app" "$OPT/tart.app.new"
  chown -R root:wheel "$OPT/tart.app.new"; chmod -R go-w "$OPT/tart.app.new"
  rm -rf "$OPT/tart.app.old"; [ -e "$OPT/tart.app" ] && mv "$OPT/tart.app" "$OPT/tart.app.old"
  mv "$OPT/tart.app.new" "$OPT/tart.app"; rm -rf "$OPT/tart.app.old"
  ln -sfh ../tart.app/Contents/MacOS/tart "$OPT/bin/tart"
  rm -f "$OPT/bin/softnet.new"; cp "$tmp/s/softnet" "$OPT/bin/softnet.new"
  chown "root:$U" "$OPT/bin/softnet.new"; chmod 4750 "$OPT/bin/softnet.new"
  mv -f "$OPT/bin/softnet.new" "$OPT/bin/softnet"

  step "4/5 vm-run (compiled + ad-hoc signed; Full Disk Access is granted to it)"
  # The FDA grant is tied to this exact build, so rebuild only when the source
  # changes (a toolchain update alone must not silently revoke it).
  src=$(shasum -a 256 "$root/host/vm-run.c" | awk '{print $1}')
  if [ ! -x "$OPT/bin/vm-run" ] || [ "$(cat "$OPT/bin/vm-run.src-sha256" 2>/dev/null)" != "$src" ]; then
    xcrun clang -Wall -Wextra -O2 -o "$tmp/vm-run" "$root/host/vm-run.c"
    codesign -f -s - --identifier org.dashpay.platformci.vm-run "$tmp/vm-run"
    install -m 0755 -o root -g wheel "$tmp/vm-run" "$OPT/bin/vm-run.new"
    mv -f "$OPT/bin/vm-run.new" "$OPT/bin/vm-run"
    printf '%s\n' "$src" > "$OPT/bin/vm-run.src-sha256"
    echo "vm-run rebuilt: remove and re-add $OPT/bin/vm-run under Full Disk Access"
  fi
  # vm-run's hooks, the operator tool and guest-side scripts (read by $U).
  install -m 0755 -o root -g wheel "$root/host/vm-hook" "$OPT/bin/vm-hook"
  install -m 0755 -o root -g wheel "$root/host/vmctl" "$OPT/bin/vmctl"
  rm -rf "$OPT/share.new"; mkdir "$OPT/share.new"
  cp -R "$root/linux" "$root/macos" "$root/tests" "$root/versions.env" "$root/host.env" "$OPT/share.new/"
  chown -R root:wheel "$OPT/share.new"; chmod -R go-w,a+rX "$OPT/share.new"
  rm -rf "$OPT/share"; mv "$OPT/share.new" "$OPT/share"

  # macOS guests need the account's login keychain unlocked (Virtualization
  # host key, macOS 15+). It gets its own random password, kept in a 0600 file
  # only the account reads; vm-hook unlocks it before every start. Done as the
  # account, so root never writes into its home. (No apostrophes inside the
  # quoted script below: one would end it early.)
  # `security login-keychain` exits 1 without a message for an account with no
  # GUI login session. It is not needed (Virtualization uses the default
  # keychain), so it is best-effort; under set -e it ended install in step 4
  # on every run from 2026-10-08 to 10-12.
  sudo -u "$U" -H /bin/bash -c '
    umask 077; set -e
    mkdir -p ~/.config/platformci
    pw=~/.config/platformci/keychain-pw
    [ -s "$pw" ] || openssl rand -base64 32 | tr -d "\n" > "$pw"
    if [ ! -f ~/Library/Keychains/login.keychain-db ]; then
      printf "create-keychain -p \"%s\" login.keychain\n" "$(cat "$pw")" | security -i >/dev/null
    fi
    security list-keychains -d user -s login.keychain
    security default-keychain -d user -s login.keychain
    security login-keychain -d user -s login.keychain 2>/dev/null || true
    printf "unlock-keychain -p \"%s\" login.keychain\n" "$(cat "$pw")" | security -i >/dev/null
    security show-keychain-info login.keychain >/dev/null 2>&1 || {
      echo "the login keychain does not open with $pw (password file lost?)."
      echo "It holds only Virtualization host keys: delete ~/Library/Keychains/login.keychain-db and re-run."
      exit 1; }
    security set-keychain-settings login.keychain
    security show-keychain-info login.keychain'

  step "5/5 launchd plists (installed, not loaded)"
  write_plist linux; write_plist macos
  "$OPT/bin/tart" --version
  ls -l "$OPT/bin"
  case $TART_HOME in
    /Volumes/*) cat <<EOF

TART_HOME is on an external volume. Grant Full Disk Access once:
  System Settings -> Privacy & Security -> Full Disk Access -> "+"
  -> Cmd+Shift+G -> $OPT/bin/vm-run -> Open, and make sure its toggle is ON.
EOF
  esac
  echo "Nothing was started. Next: create the VMs as $U (see PLAYBOOK.md)."
}

do_enable() {
  check_kind "${1:-}"; local vm; vm=$(vm_name "$1")
  [ -d "$TART_HOME/vms/$vm" ] || { echo "VM $vm does not exist in $TART_HOME yet"; exit 1; }
  launchctl enable "system/org.dashpay.platformci.$1"   # undo a disable, which outlives reboots
  launchctl print "system/org.dashpay.platformci.$1" >/dev/null 2>&1 && { echo "already loaded"; return; }
  launchctl bootstrap system "$(plist_path "$1")"
  echo "loaded org.dashpay.platformci.$1"
}

do_disable() {
  check_kind "${1:-}"
  local job=system/org.dashpay.platformci.$1 i
  # Disabled survives a reboot. Bootout alone doesn't: RunAtLoad would start
  # the VM, and its runner, at the next boot.
  launchctl disable "$job"
  launchctl print "$job" >/dev/null 2>&1 || { echo "not loaded (disabled)"; return; }
  launchctl bootout "$job" 2>/dev/null || true      # may return "in progress" while vm-run stops the guest
  for ((i = 0; i < 130; i++)); do
    launchctl print "$job" >/dev/null 2>&1 || { echo "unloaded and disabled org.dashpay.platformci.$1 (guest shut down by vm-run)"; return; }
    sleep 1
  done
  echo "org.dashpay.platformci.$1 is still loaded after 130 s (it stays disabled)"; exit 1
}

do_reload() { do_disable "${1:-}"; do_enable "${1:-}"; }

do_status() {
  for k in linux macos; do
    out=$(launchctl print "system/org.dashpay.platformci.$k" 2>/dev/null || true)
    if [ -z "$out" ]; then
      launchctl print-disabled system | grep "\"org.dashpay.platformci.$k\" => disabled" >/dev/null &&
        echo "$k: not loaded, disabled (enable $k to start it)" || echo "$k: not loaded"
      continue
    fi
    printf '%s: ' "$k"; printf '%s\n' "$out" | awk '/^\t(state|pid|runs|last exit code) /{sub(/^\t/,""); printf "%s; ", $0} END{print ""}'
  done
}

case ${1:-} in
  install) do_install ;;
  enable) do_enable "${2:-}" ;;
  disable) do_disable "${2:-}" ;;
  reload) do_reload "${2:-}" ;;
  status) do_status ;;
  *) sed -n 2,8p "$self"; exit 1 ;;
esac
