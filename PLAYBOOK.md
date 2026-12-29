# Playbook: platform runners in Tart VMs on a Mac

For infra. It moves one Mac's dashpay/platform runners into two Tart VMs: the
native macOS runner, and the Linux `rust-ci` container that runs under Colima
today. The old runners keep serving production until step 6. Every step before
that runs alongside them and can be thrown away. See [DESIGN.md](DESIGN.md)
for why it's built this way.

Validated on pasta's Mac Studio (macOS 27.0.1, 16 cores, 64 GB); evidence in
[VALIDATION.md](VALIDATION.md).

## 0. Prerequisites

- An Apple Silicon Mac on **macOS 26 or later**. The macOS guest is macOS 26,
  and Virtualization.framework won't run a macOS guest newer than its host.
  Validated on 27.0.1.
- Xcode or the Command Line Tools on the host, so the installer can compile
  `vm-run`.
- A volume with about 500 GB free for the VMs:
  - macOS image: 140 GB, plus its 62 GB OCI cache;
  - Linux: 250 GB sparse.
- **RAM: 64 GB.** The guests take 24 GiB (Linux, plus 16 GB guest swap) and
  16 GiB (macOS). Linux can't go lower: the Rust test build OOM-killed `ld`
  at 16 GiB. Until cutover they share the Mac with the old runners, and
  everything contends. On a tighter Mac, keep the VMs held
  (`vmctl hold KIND`) except while validating.
- An admin login on the Mac with screen access, for one Full Disk Access grant.
- A machine with `gh` authenticated as a dashpay org admin, to mint runner
  registration tokens.
- **Other VMs on the Mac.** List them (UTM, Parallels, other Tart VMs) and
  who owns them. They share macOS's DHCP server with these VMs, and a fault
  there takes their IPv4 away (see DESIGN.md, "The Mac's DHCP server is
  shared"). Run `vmctl hostcheck` before step 3 as a baseline. `vmctl check`
  runs it again once each VM is up; after that, confirm the other VMs still
  have IPv4. To see bootpd's log too, run as an admin:
  `log show --last 1h --predicate 'process == "bootpd"' | grep 'create failed'`
  (it should print nothing).

## 1. Configure

```sh
git clone https://github.com/PastaPastaPasta/platform-tart-runners ~/platform-tart-runners && cd ~/platform-tart-runners
cp host.env.example host.env
```

Edit `host.env`:
- `ACCOUNT_UID`: a free UID (`dscl . -list /Users UniqueID`).
- `TART_HOME`: where the VM disks live.
- `EXTRA_BLOCK`: **the site's public WAN IP** as `/32`. Routers answer some
  services on the WAN address to traffic from inside. Softnet allows global
  addresses, so this has to be blocked explicitly. Find it with
  `curl -4 ifconfig.me`.
- `OPERATOR_KEY` (optional): an SSH public key for running `vmctl` as the
  account over SSH. Without one, use `sudo -u platformci`.
- VM sizes. vCPUs are what bound the guests' share of the host; launchd
  priority settings don't reach them (DESIGN.md, Sizing).

**Check the Linux contract pins in `versions.env`** against what your Colima
runners use today:
- `RUNNER_IMAGE`: the `dash-selfhosted-image` digest;
- `DSI_COMMIT`, `DSI_COMPOSE_SHA` and `DSI_SMOKE_SHA`: the
  dash-selfhosted-image commit and the sha256 of its `compose.yaml` and
  `smoke-test.sh`. A newer image can need a newer compose file, so move them
  together.

`vmctl check linux` smoke-tests whatever is pinned.

## 2. Install (root)

```sh
sudo bash host/install-root.sh install
```

- **What it does:**
  - creates the hidden, non-admin account and its own group;
  - installs pinned Tart (Cirrus Developer ID checked) and Softnet
    (sha256-checked, setuid root, executable only by the account's group)
    into `/opt/platformci`;
  - compiles `vm-run` and installs `vm-hook` and `vmctl`;
  - gives the account a login keychain with its own random password in
    `~platformci/.config/platformci/keychain-pw`. Virtualization.framework
    keeps macOS guests' host keys there and refuses to boot them while it's
    locked; `vm-hook` unlocks it before every start;
  - writes two launchd plists.

  Nothing starts. A running VM keeps its old plist until
  `install-root.sh reload KIND`.
- **Full Disk Access, if `TART_HOME` is on an external volume:** grant it to
  `/opt/platformci/bin/vm-run`. Go to System Settings → Privacy & Security →
  Full Disk Access → **+** → ⌘⇧G, enter the path, and turn it on.
  - Tart inherits the grant from `vm-run`.
  - Without the grant, `/Library/Logs/platformci/<kind>.log` shows
    `utimensat(2) failed: Operation not permitted`.
  - `vm-run` is ad-hoc signed, so the grant is tied to that exact build.
    `install` rebuilds it only when `vm-run.c` changes. If it prints
    `vm-run rebuilt`, remove the old Full Disk Access entry and add it again.

In the commands below, `vmctl` means `sudo -u platformci /opt/platformci/bin/vmctl`.

**Back up `$TART_HOME/tokens/platform-macos`.** After provisioning it is the
only root credential for the macOS guest: no SSH, no Screen Sharing, and
admin's password is random. If it's lost, the guest has to be rebuilt
(`vmctl` refuses to mint a new one for an already gated guest).

## 3. Linux VM

```sh
vmctl create linux                                  # pulls ~5 GB, sizes the VM, random MAC
sudo bash host/install-root.sh enable linux         # launchd starts it
vmctl provision linux                               # DNS, Docker, infra compose + digest
vmctl check linux                                   # infra smoke-test.sh + compose contract + hostcheck
vmctl t2 linux "<mac LAN IP> <mac tailnet IP> <WAN IP> <router IP> <other LAN hosts>"
```

- **`check`** must print `IMAGE_CONTRACT_OK`, `UNREGISTERED_RUNNER_FAILS_CLOSED`
  and `compose contract: ok`.
- **`t2`** must print `T2 PASS`. Include the Mac's IPv6 addresses in the
  targets too.

## 4. macOS VM

```sh
vmctl create macos                                  # pulls ~62 GB
sudo bash host/install-root.sh enable macos
vmctl provision macos                               # two phases with a reboot between them
vmctl check macos
vmctl t2 macos "<same targets>"
```

- **`check`** must print `CHECK PASS`. That covers:
  - the agent runs as root;
  - `ci` owns the GUI session, isn't an admin and has no sudo;
  - no sshd;
  - Xcode 26 or later (the pinned image ships 27, matching the hosts);
  - cmake, cbindgen and gh on the runner PATH; gmp, llvm, gnupg and
    protobuf in Homebrew; Rust 1.92 for `ci` with rustfmt and clippy, and
    cargo-nextest;
  - a login keychain;
  - an iPhone simulator on the newest runtime that actually boots.
- **`t2`** must print `T2 PASS`.

## 5. Register for validation (no production labels)

**The Studio only: leave the fork first.** The Studio's VMs are registered
to the fork `PastaPastaPasta/platform`. Remove those registrations with
removal tokens from the fork (needs admin on it, so pasta):

```sh
gh api -X POST repos/PastaPastaPasta/platform/actions/runners/remove-token --jq .token | vmctl unregister linux
gh api -X POST repos/PastaPastaPasta/platform/actions/runners/remove-token --jq .token | vmctl unregister macos
```

Check both have gone from the fork's runner list. If `unregister` fails,
delete the runner on GitHub
(`gh api -X DELETE repos/PastaPastaPasta/platform/actions/runners/<id>`), then
clear its local state:
- Linux:
  `vmctl exec linux bash -c 'cd /opt/platform-runner && docker compose down && docker volume rm platform-runner_registration'`;
- macOS (`unregister` has already uninstalled the service):
  `vmctl exec macos bash -c 'cd /Users/ci/actions-runner && rm -f .runner .credentials .credentials_rsaparams'`.

**Then, on every Mac,** mint each token on the admin machine and pipe it in.
It's never written to disk outside the guest.

```sh
# Linux: infra's validation label only. Production Rust jobs require rust-ci, so none land here.
gh api -X POST orgs/dashpay/actions/runners/registration-token --jq .token |
  vmctl register linux https://github.com/dashpay mac-runner-<host>-linux-arm64-tart rust-ci-validation,mac-runner-<host>-linux-arm64-tart platform-repositories
# macOS: GitHub always adds self-hosted,macOS,ARM64, which production jobs
# select. So it registers only at cutover (step 6).
```

The Linux runner gets `self-hosted,Linux,ARM64,rust-ci-validation`. Nothing in
the group's three repos (platform, platform-internal, dash-platform-website)
selects that set without `rust-ci`; checked 2026-10-12.

Then prove it with a real ARM64 image validation job. It runs when a PR
touches `.github/runner-requirements.arm64.json`, which is infra's existing
gate. The old `mac-runner-*-linux-arm64` runners carry `rust-ci-validation`
too, so check which runner took the job.

Also prove the unattended restart:
1. `sudo launchctl kickstart -k system/org.dashpay.platformci.linux`, and the
   same for `.macos`. Check the runner comes back online.
2. Reboot the Mac. That kills any job the old runners are running, so drain
   them first, and agree a time with whoever else uses the Mac. Check both
   VMs come back, and that `vmctl exec macos /usr/bin/true` works.

## 6. Cut over

One Mac at a time. The old runners, all in `platform-repositories`:

| Mac | macOS | Linux (Colima) |
|---|---|---|
| Studio | `mac-runner-pasta` | `mac-runner-pasta-linux-arm64` |
| Brian's | `mac-runner-brian` | `mac-runner-brian-linux-arm64` |

The new runners are named after the old ones with a `-tart` suffix, and carry
their name as a label like infra's runners: `mac-runner-<host>-linux-arm64-tart`
and `mac-runner-<host>-tart`. The suffix keeps them apart from the old
registrations, which stay for rollback.

Look up a runner's id with
`gh api --paginate orgs/dashpay/actions/runners --jq '.runners[] | select(.name=="NAME") | .id'`.

1. **Drain.** GitHub can't pause a self-hosted runner. Wait until the old
   runner is idle (`busy: false`), then stop it in the next step before it
   takes another job.
2. **Linux:**
   - Add `rust-ci` to the new runner:
     `gh api -X POST orgs/dashpay/actions/runners/<id>/labels -f 'labels[]=rust-ci'`.
   - Stop the old Colima VM and container, and turn off whatever starts them
     again. On the Studio that was the dash-ci runtime guard in
     `githubrunner`'s crontab: `@reboot` and `*/5 … ensure-runtime.sh`. It
     restarted Colima two minutes after a stop. Back up the crontab and
     comment out those two lines. A stopped container stays stopped
     (`restart: unless-stopped`).
   - Removing `rust-ci` and `rust-ci-validation` from the old runner first
     makes it go idle without cancelling a job.
3. **macOS:**
   - Stop the old native runner and keep it off across reboots:
     `sudo launchctl disable system/<label>`, then
     `sudo launchctl bootout system/<label>`. Keep its registration for
     rollback.
     - Find the label with `ls /Library/LaunchDaemons | grep actions.runner`
       (the Studio's is `actions.runner.dashpay.mac-runner-pasta`). If
       it's a LaunchAgent in a user's `~/Library/LaunchAgents` instead, use
       `gui/<uid>/<label>` in place of `system/<label>`.
     - Confirm it stopped: `pgrep -fl Runner.Listener` shows no process for
       that account.
   - Register the VM runner in the platform runner group:
     `gh api -X POST orgs/dashpay/actions/runners/registration-token --jq .token |
     vmctl register macos https://github.com/dashpay mac-runner-<host>-tart mac-runner-<host>-tart platform-repositories`.
4. **Watch the next jobs land and pass.** The macOS runner serves more than
   platform's Swift jobs:

   | Repo | Job | Selects |
   |---|---|---|
   | platform | Swift SDK build + tests; `release-swift-sdk` (every release); UI smoke (dispatch) | `self-hosted, macOS, ARM64` |
   | platform-internal (default branch `v4.1-dev`) | Rust workspace tests (macOS), Rust wallet tests, Swift SDK build | `self-hosted, macOS, ARM64` |
   | dash-platform-website | `test (macos-self-hosted, node 20)` on every push | `self-hosted, macOS, ARM64` |
   | platform | Rust workspace tests, ARM64 image validation | `rust-ci` / `rust-ci-validation` (Linux) |

   Dispatch `swift-example-app-ui-smoke` once. Keep the old macOS runner's
   registration until a platform release has run `release-swift-sdk` on the
   VM.

**After a burn-in** (a week of normal traffic, say), in this order:
1. Make sure the old runners' services are disabled, not just stopped (step
   6.2 and 6.3), so nothing restarts them.
2. Delete the old registrations in the org runner settings.
3. Remove the Colima VM and the old runner's LaunchDaemon and files from the
   Mac.

Until then they're the rollback.

## Rollback

1. **Take the new runners out of the pool**, while their VMs still run:
   - **macOS:** unregister it (Day-2, "Unregister"). GitHub's default labels
     `self-hosted,macOS,ARM64` can't be removed, so a registered VM runner is
     always in the production pool. If `unregister` fails, delete it:
     `gh api -X DELETE orgs/dashpay/actions/runners/<id>`.
   - **Linux:** unregister or delete it the same way. Removing only
     `rust-ci` leaves a validation runner, which is also fine.
2. **Stop the VMs:**
   `sudo bash host/install-root.sh disable macos` (and/or `linux`). The guest
   shuts down cleanly, and `disable` keeps it off across reboots; `enable`
   turns it back on. `vmctl unregister` needs the VM running, so do step 1
   first.
3. **Turn the old runners back on:** `sudo launchctl enable system/<label>`,
   then `sudo launchctl bootstrap system /Library/LaunchDaemons/<label>.plist`,
   and start Colima.

No workflow changes at any point.

## Day-2

| Task | How |
|---|---|
| Status | `sudo bash host/install-root.sh status`, logs in `/Library/Logs/platformci/` |
| Maintenance stop (no sudo) | `vmctl hold KIND` … `vmctl tart KIND set …` … `vmctl release KIND` |
| Run in a guest | `vmctl exec KIND CMD…` (root, non-interactive); scripts: `vmctl exec KIND bash -s < script` |
| Linux image bump | edit `RUNNER_IMAGE` and the `DSI_*` pins in `versions.env`, re-run `install` and `vmctl provision linux`, then `vmctl exec linux bash -c 'cd /opt/platform-runner && docker compose up -d'` |
| Linux runner version | nothing to do: `platform-runner-update.timer` in the guest moves the runner to the newest release at least 14 days old, only while it is idle, and goes back if it doesn't start. Log: `vmctl exec linux journalctl -u platform-runner-update`. A version that failed is named in `/opt/platform-runner/runner/failed`; delete that file to try it again. |
| Rust bump on the v4.x branches | add the version to `MAC_RUST_TOOLCHAINS` in `versions.env`, re-run `install`, then, while the runner is idle, `vmctl provision macos` and `vmctl check macos` |
| Xcode bump | new `MACOS_IMAGE` digest and re-run `install`. Then unregister (removal token), `vmctl hold macos`, `vmctl tart macos delete platform-macos`, `vmctl create macos`, `vmctl release macos`, `provision`, `check`, `t2`, register again. The VM name is fixed, so there is no side-by-side build. |
| Agent wedged (exec fails or hangs) | `vmctl hold macos` (it may report "still running"), `vmctl tart macos stop platform-macos`, `vmctl release macos` |
| `grovedb` build fails a sha256 assertion | an earlier download timed out and left an empty `grovedbg.zip` (VALIDATION.md, item 14): `vmctl exec macos bash -c "find /Users/ci/actions-runner/_work -path '*/build/grovedb-*/out/grovedbg.zip' -size 0 -delete"` |
| Unregister | removal token: `gh api -X POST orgs/dashpay/actions/runners/remove-token --jq .token \| vmctl unregister KIND` |
| Re-register Linux after cutover | pass both labels: `… vmctl register linux https://github.com/dashpay mac-runner-<host>-linux-arm64-tart rust-ci-validation,rust-ci,mac-runner-<host>-linux-arm64-tart platform-repositories`. `rust-ci` was added through the API, so a plain re-register drops it. |
| WAN IP changed | update `EXTRA_BLOCK`, re-run `install`, then `reload linux` and `reload macos` (drain first: a reload kills the running job) |
| Other VMs on the Mac lose IPv4 | Run `vmctl hostcheck`; it names the VM that owns a bad subnet. First save a copy of `/etc/bootpd.plist` (and, as root, `/Library/Preferences/SystemConfiguration/com.apple.vmnet.plist`). If the VM is ours: `vmctl hold KIND`, plus `vmctl tart KIND set platform-KIND --random-mac` if its MAC is shared, then `vmctl release KIND`. If it isn't, its owner stops it (for example another runner's launchd job). macOS rewrites `/etc/bootpd.plist` when a network goes away or comes back; the other VMs recover at their next DHCP retry. |
| Plist change (sizes, blocks) | re-run `install`, then `sudo bash host/install-root.sh reload KIND` (drain first). If `reload` reports "still loaded", run `enable KIND` once `status` shows it unloaded. |
