# Handoff to infra

This moves each Mac's two dashpay/platform runners into Tart VMs, one Linux
and one macOS. Neither VM can reach the Mac, the LAN or the tailnet. Your
Linux runner contract carries over unchanged: same image digest, same
`compose.yaml`, same registration flow. Only the VM under Docker changes.

**Status, 2026-10-12:** the Studio's Linux runner is cut over. The Tart VM
runs as `mac-runner-pasta-linux-arm64-tart` in `platform-repositories` with `rust-ci`
and `rust-ci-validation`, and the Studio's Colima runner is stopped. The
Studio's macOS runner is still the native `mac-runner-pasta`; its Tart VM is
built and tested but registered only to pasta's fork. Brian's Mac is
unchanged. Next is your part: install it on Brian's Mac, then cut over the
remaining runners when you're ready.

- How to install, cut over and roll back: [PLAYBOOK.md](PLAYBOOK.md)
- Why it's built this way: [DESIGN.md](DESIGN.md)
- Evidence: [VALIDATION.md](VALIDATION.md)

## Why the Colima runners are slow

The Linux `rust-ci` jobs on the Macs' Colima runners take 40–90 minutes and
often get cancelled. The same job takes 11–17 minutes on `ubuntu-server-2`.
From the Studio's runner on 2026-10-12:
- **`CARGO_BUILD_JOBS=2`** in the dash-ci `compose.yaml`, set after the
  2026-09-28 linker OOM at 6 jobs. With 2 tokens, cargo builds and links the
  142 test binaries about two threads at a time: the test build took
  38 min 41 s, against 1 min 44 s on `ubuntu-server-2`.
- **A 14 GiB container cap and no swap**, which is why more jobs OOM'd.
- **A 120 GB VM disk.** The workflow prunes `target/` once it passes a third
  of the volume (40 GB), so a full build wipes the cache every few runs and
  the next run starts cold (29 min clippy).
- Brian's Linux runner shows the same pattern (49, 85 and 32 min, all
  cancelled), so it likely has the same compose file.

The Tart Linux VM uses your upstream `compose.yaml` with none of those
limits: 24 GiB plus 16 GB guest swap, no job cap, and a 250 GB disk (76 GB
prune threshold). Linking with `lld` instead of GNU `ld` would help both
setups.

## What the runners will serve

The macOS runner pool (`self-hosted, macOS, ARM64`) serves three repos in
`platform-repositories`, not only platform's Swift jobs. Jobs from 2026-09-28
to 10-12:

| Repo | Job | Runs | In the VM |
|---|---|---|---|
| dash-platform-website | `test (macos-self-hosted, node 20)` | 60 | green, by hand (2,565 tests) |
| platform-internal (default branch `v4.1-dev`) | Rust workspace tests (macOS) | 6 | green on the fork, 19 min (13,329 tests) |
| platform-internal | Rust wallet tests (macOS), when only wallet crates change | 0 | not yet run; same tools |
| platform-internal, platform | Swift SDK build + tests | 7 | green |
| platform | `release-swift-sdk` (every release), UI smoke (dispatch) | — | not yet run |

The Linux runner serves platform's `rust-ci` and `rust-ci-validation` jobs.

## What's tested

| | Studio result |
|---|---|
| Real `Rust workspace tests` and `ARM64 runner image validation` on the Linux VM | green, fork run 37888489900 |
| Real `Swift SDK build + tests` on the macOS VM | green, same run |
| Your `smoke-test.sh` against the pinned digest, inside the VM | `IMAGE_CONTRACT_OK`, `UNREGISTERED_RUNNER_FAILS_CLOSED` |
| Network isolation (T2): the Mac, LAN, tailnet, WAN IP, router, IPv6, link-local | all 263 private probes blocked, both VMs |
| macOS guest checks: Xcode 27, simulator boots, `ci` non-admin, no sudo, SSH or VNC, the Rust job's tools | `CHECK PASS` under r3 |
| SIGTERM to `vm-run`, as launchd sends it: clean guest shutdown, restart, runner back online | both VMs; under r3 the stop takes 7 s (macOS) and 1 s (Linux). Under r2, macOS took 115 s of the 120 s budget during a load spike |
| Unplanned host restart (power loss, 2026-10-11) | both VMs came back and both runners went online. The Linux VM then passed `check`. The macOS guest agent never answered (see Known limits); a VM restart fixed it. |
| The Mac's shared DHCP server stays healthy with three Softnet VMs | `vmctl hostcheck` passes |

**r3** changes the launchd plists from `ProcessType=Background` to `Standard`,
makes `disable` survive a reboot, and provisions the v4.x Rust job's tools.
r3 is installed on the Studio and tested from the installed copy:
`check macos` passes, and the restart test stops the guests in 7 s (macOS)
and 1 s (Linux), against 115 s under r2 at high load.

Not tested:
- **`release-swift-sdk`.** It's the heaviest job: three fat-LTO slices with
  a 90-minute timeout, and it's dispatch-only. Keep the old macOS
  registration until a release has run on the VM.
- **The v4.x macOS Rust job's tools, through a production run.** The job
  passed on the fork (19 min). It relies on what the old runner already had,
  which r3's provisioning installs and `check macos` verifies:
  - Rust 1.92 with rustfmt and clippy;
  - `cargo-nextest`;
  - Homebrew `llvm` and `protobuf` (for protoc).

  When those branches change Rust version, add it to `MAC_RUST_TOOLCHAINS`
  in `versions.env` (VALIDATION.md, item 13).
- **UI smoke** (`swift-example-app-ui-smoke`). It's dispatch-only, and the
  fork's default branch doesn't have it. The Swift SDK job already runs
  `xcodebuild test` on an iOS simulator in the same GUI session; only
  XCUITest driving the app is unproven. Dispatch it once after cutover.
- **A planned host reboot.** The power loss showed the VMs start at boot. A
  planned reboot also exercises the clean guest shutdown.
- **Brian's Mac.** Nothing has been installed there.

## What you do

### Brian's Mac: a fresh install

Follow PLAYBOOK.md steps 0–5. Collect these first:
- **macOS 26 or later** on the host. The macOS guest is macOS 26, and a host
  can't run a newer macOS guest;
- **64 GB of RAM.** The guests take 24 GiB (Linux) and 16 GiB (macOS), and
  Linux can't go lower;
- the site's **public WAN IP** for `EXTRA_BLOCK` (`curl -4 ifconfig.me`; the
  Studio's router answered DNS on its WAN IP to traffic from inside);
- **other VMs on the Mac** and their owners. They share macOS's DHCP server
  with these VMs. Take a `vmctl hostcheck` baseline before step 3;
- about 500 GB free on the volume for `TART_HOME`;
- screen access as an admin once, for the Full Disk Access grant (only if
  `TART_HOME` is on an external volume).

Expect a few hours, most of it downloads: about 5 GB for Linux and 62 GB for
macOS.

### Studio: Linux done, macOS left

Done on 2026-10-12:
- r3 installed; `check macos` passes.
- `mac-runner-pasta-linux-arm64` lost its `rust-ci` and `rust-ci-validation`
  labels and went idle. Its Colima container and VM are stopped, and its
  registration is kept for rollback.
- The dash-ci runtime guard in `githubrunner`'s crontab (`@reboot` and
  `*/5 ensure-runtime.sh`) restarted Colima two minutes after the stop, so
  its two lines are commented out with the marker `paused-for-tart-cutover`.
  The original crontab is in
  `~githubrunner/.local/share/dash-ci/crontab.pre-tart-20261012`. Brian's
  Mac likely has the same guard: pause it when you stop Colima there.
- The Tart Linux runner moved from the fork to the org with `rust-ci` and
  `rust-ci-validation`, first as `studio-tart-linux-arm64`, then renamed to
  `mac-runner-pasta-linux-arm64-tart` after its first production job.

Left: cut over macOS (PLAYBOOK.md step 6.3). The macOS VM is still
registered to the fork as `studio-tart-macos`: unregister it there first,
then register it as `mac-runner-pasta-tart`
(PLAYBOOK.md step 5, "The Studio only").

**Linux rollback on the Studio:** `vmctl unregister linux` (removal token)
and `sudo bash host/install-root.sh disable linux`. Restore the crontab from
the backup, start Colima as `githubrunner` (`colima start -p dash-rust`, then
`docker start dash-rust-runner`), and add `rust-ci` and `rust-ci-validation`
back to `mac-runner-pasta-linux-arm64`.

### Both Macs: cut over

PLAYBOOK.md step 6, one Mac at a time. Linux first: add `rust-ci` to the new
runner, then stop Colima and pause its cron guard. Then macOS: disable the
old LaunchDaemon, then register the VM runner.

| Mac | Old macOS runner | Old Linux runner |
|---|---|---|
| Studio | `mac-runner-pasta` (still serving) | `mac-runner-pasta-linux-arm64` (stopped; replaced by `mac-runner-pasta-linux-arm64-tart`) |
| Brian's | `mac-runner-brian` | `mac-runner-brian-linux-arm64` |

All four are in the `platform-repositories` group. No workflow file changes
at any point. Rollback unregisters the new runners, disables their VMs
and turns the old runners back on: PLAYBOOK.md, "Rollback".

## Before you start

- **The Linux contract pins.** `versions.env` pins
  `dash-selfhosted-image@sha256:2ef7934f…` and dash-selfhosted-image commit
  `dc74915`, the versions validated on 10-09. If your Colima runners have
  moved on, update `RUNNER_IMAGE` and the `DSI_*` pins together.
- **The macOS VM gets the default labels** `self-hosted,macOS,ARM64`, which
  every macOS job in the table selects. So it can only join the org at
  cutover, not before, and rollback has to unregister it.
- **A validation job can land on the old runners too.** They carry
  `rust-ci-validation` as well. Check which runner picked the job up.

## Known limits

- **Contention.** Both VMs at full load on one Mac, plus the old runners
  before cutover, compete for CPU. That's accepted. The guests' vCPUs run at
  normal priority whatever launchd says, so the `host.env` vCPU counts are
  the control (DESIGN.md, Sizing).
- **The macOS guest agent can stop answering.** Then `tart exec` fails, so
  `vmctl` commands fail and a stop is forced after 100 s. The runner itself
  keeps working.
  - It's happened two ways. A local vsock connect and close inside the guest
    wedges the agent; that's a tart-guest-agent bug. And after the 10-11
    power loss the agent ran but never answered, cause unknown.
  - Check `vmctl exec macos /usr/bin/true` after every reboot.
  - Recovery: PLAYBOOK.md, Day-2, "Agent wedged".
- **Root credential for the macOS guest.** After provisioning,
  `$TART_HOME/tokens/platform-macos` is the only way in. Back it up.
- **Persistent runners**, as today. Ephemeral runners are future work
  (DESIGN.md, Future).
- **The shared DHCP server.** On 2026-10-08 a malformed subnet stopped
  macOS's bootpd serving any shared-NAT VM on the Studio, including a
  colleague's UTM VM. The guards are a random MAC at `create`, a refusal to
  start on a shared MAC, and `vmctl hostcheck`. If the other VMs on a Mac
  lose IPv4, see PLAYBOOK.md, Day-2.
