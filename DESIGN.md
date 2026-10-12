# Platform Mac runners in Tart VMs: design

Status: r3 (2026-10-12): r2 (2026-10-09, after code review and the first
validation run) plus `ProcessType=Standard` (Sizing). Built and validated on pasta's Mac Studio first, then
handed to infra as a playbook ([PLAYBOOK.md](PLAYBOOK.md)) for the Studio and
the second Mac (`mac-runner-brian*`).

## Goal

Each Mac that serves dashpay/platform CI runs two runners today:

| Today | Runs as | Serves |
|---|---|---|
| `mac-runner-<host>` native macOS runner | host account `githubrunner` | `[self-hosted, macOS, ARM64]`: platform's swift-sdk-build, UI smoke and release-swift-sdk; platform-internal's macOS Rust workspace and wallet tests (v4.x branches); dash-platform-website's Node test |
| `mac-runner-<host>-linux-arm64` | infra's `dash-selfhosted-image` container in a Colima VM | `[self-hosted, Linux, rust-ci]` and `rust-ci-validation`: Rust workspace and wallet jobs |

Both can reach far more than CI needs:

- The native runner is a host account, so jobs can reach every loopback
  service on the Mac, the LAN and the tailnet.
- The Colima VM reaches the Mac's 127.0.0.1 through Lima's user-mode gateway,
  `host.lima.internal`; the 2026-10-07 probe confirmed it.
- Per-account pf rules don't close this. They leak on 127.0.0.1 and ::1; see
  dash's coregithubrunner notes.

Target: **both runners in Tart VMs on Softnet networking.** Each VM can reach
only the public internet. The Mac, the LAN, the tailnet and link-local
addresses are blocked per packet, by destination address, outside the guest.

## Hard constraints

1. **Do not break production CI.**
   - Nothing changes on the existing runners, their registrations or labels,
     the `githubrunner` account, or dashpay/platform workflows.
   - New runners never carry a production label **in the dashpay org** until
     infra cuts over. During validation they are registered only to a fork.
2. **Keep infra's Linux contract byte for byte.**
   - Same `dash-selfhosted-image` digest and the same `compose.yaml`: uid
     1001, `cap_drop: ALL`, `no-new-privileges`, no Docker socket.
   - Same registration flow (token file, `RUNNER_GROUP`, labels).
   - Only the VM under Docker changes: Colima becomes Tart.
3. **Keep the macOS job contract.**
   - Same Xcode major as production (27).
   - An iPhone simulator on the newest runtime.
   - Homebrew `cmake`, `cbindgen` and `gh`. For the v4.x macOS Rust jobs,
     what the old runner already had: Homebrew `gmp`, `llvm`, `gnupg` and
     `protobuf`, Rust 1.92 with rustfmt and clippy, and cargo-nextest.
   - A non-admin job user with no sudo, like `githubrunner` today.
4. **Nothing private is reachable.** The fact-finding pass found no self-hosted
   platform job that needs a LAN, tailnet or host endpoint. Required hosts are
   all public: GitHub, crates.io, static.rust-lang.org, Docker Hub, ghcr.io,
   Homebrew and protobuf releases.

## Architecture (per Mac)

```
macOS host
├─ /opt/platformci/{tart.app, bin/tart, bin/softnet (setuid root, group platformci), bin/vm-run, bin/vmctl}
├─ hidden non-admin account `platformci` (owns VM files; SSH only if OPERATOR_KEY is set)
├─ TART_HOME=/Volumes/Fast/platformci/tart     (or any volume; see FDA note)
├─ launchd  org.dashpay.platformci.linux  -> vm-run platform-linux
└─ launchd  org.dashpay.platformci.macos  -> vm-run platform-macos

platform-linux (Tart, Ubuntu 24.04 arm64)       platform-macos (Tart, macOS 26 + Xcode 27)
├─ Softnet: block RFC1918, 100.64/10,            ├─ Softnet: same block list
│  link-local, site WAN IP                      ├─ DNS 1.1.1.1 / 9.9.9.9
├─ DNS 1.1.1.1 / 9.9.9.9 (gateway is blocked)    ├─ tart exec -> guest agent RPC as root (LaunchDaemon)
├─ Docker Engine (operator-only, live-restore)  ├─ `admin`: random password, no sudo, no SSH/VNC
└─ infra compose: dash-selfhosted-image         └─ `ci` (non-admin, auto-login GUI session)
   uid 1001, cap_drop ALL, no socket               └─ actions runner as LaunchAgent (GUI session for XCUITest)
```

### Why these choices

- **Tart + Softnet.** Softnet filters every guest packet by destination address
  in userspace, outside the guest, with no per-account lookup. That's the
  property pf `user` rules lack.
  - Softnet forwards only IPv4 and ARP from the VM; every other frame type,
    IPv6 included, is dropped (`lib/proxy/vm.rs`), as are IPv4 packets with
    options (no source routing).
  - Its default already blocks non-global destinations, except the Mac's
    bridge gateway. The explicit block list closes the gateway.
  - It picks the VM's /30 from all of RFC1918 (`lib/subnet_finder`), so all
    three ranges are blocked, and Docker in the Linux guest is moved off
    172.17/16 to avoid colliding with that subnet.
  - Validated on the dash arm64 runner: T2 sent 109 private targets at 40 s
    each, all blocked, under launchd.
- **One host account for both VMs.**
  - The VM boundary is what isolates jobs. The account only owns the VM files
    and runs `tart`.
  - It's separate from `githubrunner`, so the old and new setups can run side
    by side and roll back independently.
- **Docker inside the Linux VM.** Infra's runtime contract is enforced by
  Docker, and the image's `verify --confined` check needs seccomp=2,
  NoNewPrivs and empty capability sets. Their docs already allow "Colima,
  OrbStack or Docker Desktop"; Tart is one more VM provider.
- **A GUI auto-login session for the macOS runner.**
  - XCUITest (`swift-example-app-ui-smoke`) needs WindowServer.
  - The runner runs as a LaunchAgent of the auto-login user `ci`. That's how
    GitHub's own macOS images work. (`runner` is taken: the Cirrus image
    symlinks `/Users/runner` to `/Users/admin`.)
  - It also gives `ci` a login keychain and an initialised CoreSimulator
    device set. Those were two of the 08-26 migration gotchas.
  - Stock Cirrus images serve `tart exec` from a LaunchAgent in the auto-login
    session. It moves to the root LaunchDaemon (`--run-rpc`), so the operator
    keeps root access while the session belongs to `ci`.
  - **The agent's RPC is reachable from inside the guest.** The guest's own
    vsock CID accepts local connections, and the RPC is unauthenticated. In
    the stock image, any local user could therefore run commands as `admin`,
    who has passwordless sudo, which amounts to root. So every exec goes
    through `exec-gate` (`--exec-wrapper`):
    - It runs the command only if the first stdin line matches a token. The
      token is root-only in the guest and `platformci`-only on the host, and
      `vmctl` and `vm-hook` send it.
    - It's compiled and has the hardened runtime, because the RPC lets the
      caller set environment variables (`BASH_ENV`, `DYLD_*`).
    - `vmctl check` proves a token-less exec is refused.
  - **A known denial-of-service remains.** A local vsock connect and close by
    any user wedges the agent's RPC until the VM restarts. That's a
    tart-guest-agent bug, found here on 2026-10-09.
    - The impact: `vm-run`'s graceful stop falls back to a forced stop after
      100 s. The operator recovers with `vmctl hold macos` (it may report
      "still running"), then `vmctl tart macos stop platform-macos`, then
      `vmctl release macos`.
  - **Residual risk: a rogue listener.** Unprivileged guest users can listen
    on vsock ports ≥1024, and 8080 is one. While the root agent holds the
    port (KeepAlive), nothing can take it. If a job found a way to make the
    agent exit and won the race against launchd's restart, a listener of
    its own would receive the token at the next host call (a `vmctl`
    command or a graceful stop). That needs an agent-crash bug, which isn't
    known. The proper fix is a challenge-response gate, where the gate
    prints a nonce and the host answers with HMAC(token, nonce). That's
    future work.
    - It's not an escalation.
    - Linux guests are immune, because job containers can't create AF_VSOCK
      sockets (Docker seccomp; `vmctl check linux` verifies it).
- **A graceful-stop wrapper (`vm-run`).**
  - `tart run` has no SIGTERM handler, so launchd's TERM at reboot or bootout
    kills the VM like pulling the plug.
  - SIGUSR2 requests a stop, but on a macOS guest it only shows a dialog.
  - `vm-run` traps TERM and runs `shutdown -h now` in the guest through the
    guest agent, retrying while the agent isn't up yet. After 100 s it sends
    SIGINT (`tart stop`), and after 10 s more SIGKILL, so the whole stop fits
    in launchd's `ExitTimeOut` of 120 s.
  - tart stays in vm-run's process group, so if vm-run is ever killed,
    launchd's group cleanup takes the VM down with it rather than leaving it
    unsupervised.
  - It's a compiled binary because Full Disk Access is granted to launchd's
    program and inherited by tart. Granting it to a wrapper script would mean
    granting it to `/bin/bash`. It is rebuilt only when its source changes,
    because the ad-hoc grant is tied to the exact build.
- **Pinned images.**
  - Linux: `ghcr.io/cirruslabs/ubuntu@sha256:e004f7f4…`.
  - macOS: `ghcr.io/cirruslabs/macos-tahoe-xcode@sha256:71d9dc1d…` (tag `27`,
    140 GB on disk, 62 GB download).
  - Infra container: `dashpay/dash-selfhosted-image@sha256:2ef7934f…`.
  - `compose.yaml` comes from dash-selfhosted-image `dc74915`, checked by
    sha256.
- **Persistent runners, as today.** Infra's contract accepts persistent job
  data under the fork guards. Making runners ephemeral (a fresh clone per job
  plus a JIT config) is a later phase; see "Future".

### Sizing (defaults; set per host in `host.env`)

| VM | CPU | RAM | Disk | Reason |
|---|---|---|---|---|
| platform-linux | 8 | 24 GiB + 16 GB guest swap | 250 GB | Rust workspace: the `target/` prune threshold is min(120 GB, vol/3); clippy plus nextest across the workspace |
| platform-macos | 6 | 16 GiB | 300 GB | Image is 140 GB; Rust ios+sim+darwin targets, DerivedData; release job wants 100 GB+ |

Disks are sparse, and RAM is only allocated as the guest touches it. Running
both VMs at full load at once, alongside the host's own work, will contend.
That's accepted. vCPUs are oversubscribed on purpose.

**Priority: the plists use `ProcessType=Standard`.** Host work can't be
shielded from the guests with launchd settings, so none are used:
- The guest's vCPUs run in Virtualization.framework's own XPC process
  (`com.apple.Virtualization.VirtualMachine`), which launchd starts at
  normal priority whatever the job's `ProcessType`. On the Studio, under
  r2's `ProcessType=Background`, those threads ran at priority 31 while
  `vm-run`, `tart` and `softnet` ran at 4 (`ps -M`, 2026-10-12).
- So `Background` didn't slow the guests. It slowed `softnet`, which carries
  every guest packet, and the graceful stop: with the host's load average
  over 100, a macOS stop took 115 s against launchd's 120 s `ExitTimeOut`
  (VALIDATION.md, item 11). Unloaded, it takes 8 s.
- A process can't lift launchd's `Background` clamp afterwards, neither by
  itself (`setpriority(PRIO_DARWIN_PROCESS, 0, 0)`) nor from outside
  (`taskpolicy -B -p`). Both were tested; the threads stayed at priority 4.
  That rules out un-backgrounding only the stop.
- To shield the host, give the VMs fewer vCPUs in `host.env`. That's the one
  setting that bounds what a guest can take.

Measured on the Studio:
- The first fork run compiled the whole workspace (check, clippy, test
  build) in about 7 minutes.
- The same run died in the 16 GiB first sizing: the kernel OOM-killed `ld`,
  which takes about 3.3 GB per test binary with 8 links at a time. Hence
  24 GiB plus guest swap.

## Network policy

- Softnet args: `--net-softnet-block=10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,100.64.0.0/10,169.254.0.0/16`
  plus the per-host `EXTRA_BLOCK`.
  - The default already denies non-global destinations, and the gateway is
    re-denied through RFC1918. 100.64/10 and link-local are listed so the
    policy reads explicitly.
  - **The site's public WAN IP must go in `EXTRA_BLOCK`.** It's globally
    routable, so Softnet allows it. T2 on the Studio found the router
    answering DNS on its WAN IP, port 53, to traffic from inside, through
    hairpin NAT. A dynamic WAN IP needs `EXTRA_BLOCK` updated when it
    changes.
  - The Mac's global IPv6 addresses are safe, because Softnet drops all IPv6.
- **The Mac's DHCP server is shared with other people's VMs.**
  - Softnet (0.24) gives each VM its own vmnet network: a random /30 with a
    DHCP reservation for the VM's MAC. macOS adds every such network to
    `/etc/bootpd.plist`, the same bootpd that serves every other shared-NAT
    VM on the Mac: other Tart VMs, UTM, Parallels.
  - **bootpd drops all its subnets when one is malformed**
    (`SubnetListCreateWithArray` in Apple's bootp source). Every shared-NAT VM
    on the Mac then gets no IPv4 lease.
  - **It happened on the Studio.** From 2026-10-08 17:46 to 2026-10-09 03:00,
    bootpd rejected a subnet in its config and logged
    `subnets: create failed, 'net_range' property must specify 2 values`
    about 1,900 times. A colleague's UTM VM lost IPv4.
    - The bad subnet was most likely a Softnet one. The failures began with
      the first Softnet VM and never happened while none was running. The
      file itself wasn't captured, so this is an inference.
    - CI wasn't affected. Softnet 0.24 answers its own VMs' DHCP
      (`lib/dhcp_server`) and doesn't rely on bootpd.
  - **The trigger isn't proven.**
    - For most of that window, two running VMs shared one MAC:
      `platform-linux` and the dash arm64 runner's VM, both clones of the
      Cirrus Ubuntu image (`62:49:fa:10:de:74`).
    - It cleared when `platform-linux` got a random MAC and restarted. Since
      then, three Softnet subnets have parsed fine.
    - But bootpd also failed at times when the dash runner's VM was the only
      Softnet VM running. So the shared MAC is at most part of the cause.
    - macOS keeps vmnet state in the root-only
      `/Library/Preferences/SystemConfiguration/com.apple.vmnet.plist`, which
      wasn't captured while the fault was live.
  - Guards:
    - `vmctl create` sets `--random-mac`;
    - `vm-hook prestart` refuses to start a VM whose MAC another running
      **Softnet** VM already uses. It prints that process's owner and its
      tart command, so a stale Softnet from this VM's own last run stands
      out. VMs without Softnet (plain-NAT Tart, UTM) aren't visible to it.
    - **`vmctl hostcheck`** (also run at the end of `check`):
      - runs the checks bootpd's `SubnetCreateWithDictionary` makes on every
        subnet: address, mask, a 2-value range inside the subnet, start ≤ end;
      - for a bad subnet, names the VM whose DHCP reservation is in it;
      - checks that no two Softnet VMs share a MAC;
      - checks bootpd's log for rejections in the last 15 minutes. The
        unified log is admin-only, so as the VM account it prints a note
        instead.
      - It doesn't check DHCP options, the one other thing bootpd parses.
  - If it recurs, capture `/etc/bootpd.plist` and (as root)
    `com.apple.vmnet.plist` **before** changing anything. Then stop the VM
    that `hostcheck` names, which may belong to someone else.
- **Guest DNS.** It's pinned to 1.1.1.1 and 9.9.9.9 because the DHCP resolver
  (the gateway) is blocked.
  - Linux: a `resolved` drop-in plus a netplan `use-dns: false` override on
    cloud-init's interface id `all`, with cloud-init network config disabled.
  - macOS: `networksetup -setdnsservers`.
- **Inbound.** Softnet lets the Mac open connections into the VM.
  - Guest SSH is disabled, and on macOS so is Screen Sharing.
  - `admin`'s well-known password is locked on Linux and randomised on macOS.
  - The operator uses `tart exec`, which goes through the guest agent over
    virtio-vsock, not the network.
  - `register` refuses to run until provisioning has finished, so a runner is
    never registered while the image defaults are still live.
- **Acceptance test (T2) for each VM.**
  - Probe the Mac's gateway, LAN, tailnet and IPv6 addresses, the site WAN IP,
    and the router on about 35 ports. Also probe other LAN hosts, any IPv6
    link-local neighbours, 100.100.100.100 and 169.254.169.254.
  - 40 s timeouts, all in parallel.
  - A positive control first: the same probe must reach github.com:443.
  - Pass requires every private probe blocked, no stall after the burst, and
    the required public hosts and DNS working.

## Validation without touching dashpay

The new runners are registered **only to the fork `PastaPastaPasta/platform`**,
repo-scoped, with the production label sets: `rust-ci` (plus
`rust-ci-validation`) for Linux, and the default `self-hosted,macOS,ARM64` for
macOS.

- dashpay org runners never serve a personal fork, and fork runners never
  serve dashpay. The production pool can't see them.
- On a push to a fork branch named `v*-dev`, `tests.yml` runs the **unmodified**
  workflows. `select-runner` resolves the legacy labels, the Rust workspace
  job lands on platform-linux, and swift-sdk-build lands on platform-macos.
- The UI smoke test and `release-swift-sdk` are dispatch-only. Dispatch needs
  the workflow on the fork's default branch, which is currently `v1.0-dev`.
  So that test waits on either:
  - switching the fork's default branch, or
  - running `run_tests.sh` and the smoke steps by hand inside the VM.

Proof required before writing the playbook as "tested":

| # | Check |
|---|---|
| L1 | platform-linux boots under launchd from TART_HOME. T2 passes. Infra's `smoke-test.sh` passes against the digest inside the VM, including `verify --confined`. |
| L2 | A real fork `tests.yml` push run: the Rust workspace job is green on platform-linux, with contract `verify` passing. |
| M1 | platform-macos boots under launchd, `ci` auto-logs in, and T2 passes. `check` passes: Xcode 27.x, an iPhone on the newest runtime that boots, no SSH/VNC, admin's default password gone, and token-less and wrong-token execs refused from the host. |
| M2 | The same fork run: swift-sdk-build is green on platform-macos. |
| M3 | The UI smoke test passes, through a dispatch or the same steps run by hand. |
| M4 | The pool's other macOS jobs pass: platform-internal's Rust workspace and wallet tests (macOS) from `v4.1-dev`, dash-platform-website's Node 20 test, `release-swift-sdk`. |
| R1 | `launchctl kickstart -k` on each daemon gives a graceful guest shutdown, then a restart, and the runner comes back online. |
| R2 | Host reboot: both VMs and runners come back unattended. Needs a window agreed with the user, since the Studio hosts other services. |

## Cutover (infra's step; outline, details in PLAYBOOK.md)

1. Remove the fork registrations.
   - Re-register Linux to the org group `platform-repositories` with
     `rust-ci-validation` only. GitHub adds `self-hosted,Linux,ARM64`.
     Prove one real ARM64 validation job, which is infra's own gate.
   - macOS can't be pre-registered in the org: GitHub always adds
     `self-hosted,macOS,ARM64`, which is exactly what production Swift jobs
     select. It's registered at cutover.
2. When infra is ready, drain the old runners. Then:
   - add `rust-ci` to the new Linux runner;
   - stop and disable the old native runner's LaunchDaemon, then register
     the macOS VM runner (default labels plus a name label);
   - stop the old Colima VM and its autostart.
   - Keep the old registrations, with their services disabled, for rollback.
3. Rollback unregisters the new runners, disables their VMs (which survives a
   reboot) and re-enables the old services. No workflow change is involved
   at any point.

## Future

- **Ephemeral runners.**
  - Tart clones are APFS copy-on-write, so a fresh VM per job is cheap.
  - It needs a host controller holding a GitHub App credential that mints JIT
    runner configs. That removes job-to-job persistence and the long-lived
    runner credential.
  - Infra's AMD64 candidate controller is the natural home for it.
- The dash `coregithubrunner` VM uses the same pattern and has the same gaps:
  no `vm-run`, the WAN IP is not blocked, Docker sits on 172.17/16,
  Softnet is world-executable, and its plist sets `ProcessType=Background`. It should adopt this package's host pieces.
- A Developer ID signature for `vm-run` (e.g. the org's macOS signing
  identity) would make the Full Disk Access grant survive rebuilds.
