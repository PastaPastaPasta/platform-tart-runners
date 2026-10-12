# Validation evidence

Host: pasta's Mac Studio (Apple M-series, 16 cores, 64 GB, macOS 27.0.1),
TART_HOME on `/Volumes/Fast` (external APFS). Rows L1–R1 (Linux) were run at
package commits 159435c through 79de2ee. Runners registered only to the fork `PastaPastaPasta/platform`
(repo-scoped), branch `v5.0-tart-dev` = `v5.0-dev` @ 5e5d3c8 with two
fork-only commits:
- the push-triggered `book.yml` and `tests-rs-sdk-grpc-coverage.yml` are
  removed, so the push doesn't deploy Pages or run unrelated jobs;
- one comment is added under `packages/swift-sdk/`, so the Swift job runs.

`tests.yml` and every workflow it calls are unmodified.

| # | Check | Result | Evidence |
|---|---|---|---|
| L1 | platform-linux boots under launchd from TART_HOME | PASS | launchd `org.dashpay.platformci.linux`, Full Disk Access on `vm-run` |
| L1 | infra `smoke-test.sh` against the pinned digest | PASS | `IMAGE_CONTRACT_OK`, `RUNNER_NODE_OK`, `UNREGISTERED_RUNNER_FAILS_CLOSED`; compose contract ok; job containers can't open AF_VSOCK |
| L1 | T2 network isolation (Linux) | PASS | 263 probes at 40 s: the Mac's gateway, LAN, tailnet, IPv6, WAN IP, router, R730, CGNAT, link-local. Positive control and public hosts OK |
| L2 | Real `Rust workspace tests / Tests` on platform-linux | PASS | fork run [37888489900](https://github.com/PastaPastaPasta/platform/actions/runs/37888489900), runner `studio-tart-linux-arm64`, 39 min |
| L2 | Real `ARM64 runner image validation / Tests` | PASS | same run, 8.5 min (warm `target/`) |
| M1 | platform-macos boots under launchd | PASS | after the keychain fix (`vm-hook prestart`) |
| M1 | `vmctl check macos` | CHECK PASS | Xcode 27.0, iPhone 18 Pro on iOS 27.0 boots, `ci` non-admin in the GUI session, no sudo, no SSH or VNC, admin's default password gone, exec gate active (token-less exec refused) |
| M1 | T2 network isolation (macOS) | PASS | 263 probes including the Mac's gateway |
| M2 | Real `Swift SDK build + tests (warnings as errors)` on platform-macos | PASS | same run, runner `studio-tart-macos`, 9 min |
| M1 | `vmctl provision/check macos` end to end, installed `vmctl` | PASS (2026-10-09) | `provision`: both phases through the installed path (token routing, `GATE_SRC` transfer). `check`: two false FAILs from check-script bugs (item 10); with the fixed script piped the same way as `guest()`, 24/24 ok in 5 of 5 runs. After the 2026-10-10 `install`, the installed `vmctl check macos` gives CHECK PASS, 27/27 (the 24 guest checks plus 3 host-side gate probes). `register` not re-run: the fork runner is already registered |
| M3 | UI smoke (`swift-example-app-ui-smoke`, dispatch-only) | NOT RUN | needs the workflow on the fork's default branch |
| R1 | Linux: SIGTERM to `vm-run` → graceful stop → launchd restart → runner online | PASS | guest down in 4 s, restarted 5 s later, runner online about 2 min later |
| R1 | macOS: the same | PASS (2026-10-09), with a caveat | Run 1 (11:50): gated `shutdown` ran in the guest 79 s after SIGTERM, the guest shut down cleanly, `vm-run` saw it at 115 s, restarted 20 s later, runner listening 33 s after that. Run 2 (12:02): SIGTERM to `vm-run` exit in 8 s. Run 1 came during a host load spike (see item 11) |
| R1 | Both VMs again under r3 (`ProcessType=Standard`), SIGTERM to `vm-run` as launchd sends it | PASS (2026-10-12) | `vm-run`, `tart` and `softnet` at priority 20 (were 4). macOS at load 29–58: guest stopped 6 s after SIGTERM, launchd restarted `vm-run` at once, runner online 15 min later. Linux at load 10–41: guest stopped in 1 s, agent answered 6 s after the restart, runner online. Under r2, the same macOS stop took 115 s at load over 100 |
| M1 | r3 `install`, `provision macos` and `check macos` from the installed copy | CHECK PASS (2026-10-12) | 30 guest checks plus `hostcheck`, including the new ones: Homebrew `gmp llvm gnupg protobuf`, cargo-nextest 0.9.144, Rust 1.92 with rustfmt and clippy. `provision` re-ran on the provisioned VM without a reboot and topped up the existing toolchain. Getting `install` there took two fixes (items 15 and 16) |
| P1 | First production job: dashpay/platform `Rust workspace tests / Tests` on the Tart Linux VM | PASS (2026-10-12) | [run 38287214108](https://github.com/dashpay/platform/actions/runs/38287214108/job/114941273096), 49 min from a fully cold cache: `actions/checkout` deleted the fork's old checkout because its remote differed, so `target/` was 0 MB. Clippy 3 min (974 crates), nextest 26 min, shielded tests 15 min, doctests 4 min. The Colima runner spent 38 min 41 s on the test build alone that morning, with a partial cache. Runner then renamed `mac-runner-pasta-linux-arm64-tart` |
| R2 | Host reboot, unattended return | PARTIAL (2026-10-11, unplanned) | A power loss restarted the Studio at about 13:19. launchd started both VMs at boot (`tart` up 20 h 18 m at 09:37 on 10-12), and both fork runners were online the next morning. The Linux VM then passed `vmctl check linux` in full. The macOS guest agent ran but never answered `tart exec` (item 12); `hold`, `tart stop` and `release` brought it back, about 7½ minutes to boot at host load 350–550. A planned reboot, which also tests the clean guest stop, still needs a window |
| M4 | dash-platform-website's `test (macos-self-hosted, node 20)`, by hand | PASS (2026-10-12) | `main` @ 6d48112 without its `sites/` content, run as `ci` in the VM: Node 20.20.2, `npm ci` 43 s, typecheck 34 s, `npm test` 67 s, 97 test files and 2,565 tests passed. The copy was deleted afterwards |
| M4 | platform-internal's Rust workspace tests (macOS), from `v4.1-dev` | PASS (2026-10-12), attempt 5 | fork branch `v4.1-tart-dev` (`v4.1-dev` @ 4d8f8ca plus the same two kinds of fork-only commit), run [38268437243](https://github.com/PastaPastaPasta/platform/actions/runs/38268437243). Attempt 1 failed at `cargo fmt` (no rustfmt for 1.92), attempt 2 in clippy's build (no protoc); item 13. Attempt 3 got past both and failed in clippy's build: grovedb's build script timed out downloading a 3 MB GroveDBG zip from GitHub (reqwest's 30 s default) at host load about 400, with r2's background-priority `softnet`. The same download from the VM took 0.3 s once the load fell to 35. Attempt 4 failed the script's hash check in 6 s: attempt 3 had left an empty `grovedbg.zip` in the persistent `target/` (item 14). Deleted by hand. **Attempt 5 passed in 19 min**: fmt, clippy, machete, nextest (13,329 passed, 804 skipped), the shielded tests and coverage. The needed tools were installed in the VM by hand, matching r3's provisioning |
| M4 | `release-swift-sdk` | NOT RUN | dispatch-only, like M3 |
| H1 | `hostcheck`, run as `platformci`: the Mac's shared DHCP server is healthy with all three Softnet VMs running | PASS (2026-10-09 09:43) | All 4 bootpd subnets parse and no MAC is shared. Broken copies of the plist are all caught, with the owning VM named: a 1-value range, a 3-value range, a range outside its subnet, start > end, a bad mask. The unified log is admin-only, so `platformci` gets a note; an admin's `log show` has no `create failed` since 02:47. A colleague's UTM VM (`bridge100`) holds its lease and answers ping |

## Failures found and fixed during validation

1. **The Linux VM ran out of memory at 16 GiB.** `ld` was OOM-killed: about
   3.3 GB per test binary, with 8 links in parallel. Now 24 GiB plus 16 GB
   guest swap.
2. **Router hairpin.** The site's WAN IP was reachable: the router answers DNS
   on its WAN IP, port 53, to traffic from inside. Fixed with the per-host
   `EXTRA_BLOCK`.
3. **macOS guests failed under launchd** with `VZErrorDomain -9` ("Failed to
   create new HostKey"). The account's login keychain must be unlocked; it
   gets its own random password, and `vm-hook prestart` unlocks it by
   absolute path.
4. **Root RPC reachable from inside the guest.** The guest agent's exec RPC
   accepts connections from inside the guest, unauthenticated, as root. Fixed
   with the token gate (`exec-gate`) and the pinned agent 0.15.0.
5. **Lockout.** The image's agent 0.14.x exits on `--exec-wrapper`, which
   locked the first macOS VM out; it was recreated. Provisioning now refuses
   to gate unless the agent supports it.
6. **Agent wedge.** A local vsock connect and close wedges the agent's RPC
   until the VM restarts. That's an upstream bug, documented as a known
   denial-of-service, not an escalation.
7. **Missing `/sbin`.** The guest agent's PATH has no `/sbin` on macOS, which
   broke graceful shutdown and made T2 skip the gateway. Fixed.
8. **vm-run stop bugs.** The code review found a signal race, an orphaned
   VM, an unbounded wait, and a symlink-following root path. Fixed.
9. **The Mac's DHCP broke for other people's VMs.** This was an incident, not
   a test failure.
   - From 2026-10-08 17:46 to 2026-10-09 03:00, bootpd rejected a subnet in
     its config, most likely a Softnet one, and served no IPv4 to any
     shared-NAT VM on the Studio. A colleague's UTM VM lost IPv4. CI was
     unaffected: Softnet answers its own VMs' DHCP.
   - It cleared when infra gave `platform-linux` a random MAC: it had shared
     `62:49:fa:10:de:74` with the dash runner's VM. But bootpd also failed
     while the dash VM was the only Softnet VM, so the trigger isn't proven.
   - Guards: `--random-mac` at `create`, a `vm-hook prestart` refusal on a
     MAC shared with a running Softnet VM, and `vmctl hostcheck`, which
     parses every bootpd subnet as bootpd does and names the owner of a bad
     one. See DESIGN.md.
10. **`check macos` gave two wrong results.** `pgrep` skips its own
    ancestors, and under `tart exec` the guest agent is one, so "agent RPC
    runs as root" always failed; it now reads `ps`. And `cmd | grep -q` under
    `pipefail` races: `grep -q` exits at the first match, `cmd` can die of
    SIGPIPE, and the pipe reports a miss. The hardened-runtime check failed
    5 times in 40 that way. Three checks where a match means FAIL (`ci` is an
    admin, has sudo, runs an ungated agent) could have printed a false "ok"
    the same way. Every such pipe now uses `grep >/dev/null`.
11. **The stop path runs at background priority.** The launchd plists set
    `ProcessType=Background` (DESIGN.md, Sizing), which `vm-run`, its stop
    helper and Tart inherit. In R1 run 1 the Studio's load average was over
    100 (later 587 at 1 minute), from the host's other work while both
    runners were idle. The gated `shutdown` reached the guest 79 s after
    SIGTERM, and `vm-run`'s own 100 s fallback didn't fire on time: it woke at
    115 s and found Tart already gone. The guest shut down cleanly, inside
    launchd's 120 s `ExitTimeOut`, but with little margin. Under the same
    load, a stop that doesn't make it is a hard power-off of the guest.
    **Fixed in r3: the plists use `ProcessType=Standard`.** On 2026-10-12,
    `ps -M` under `Background` showed `vm-run`, `tart` and `softnet` at
    priority 4 but the guests' vCPU threads, in Virtualization.framework's
    own XPC process, at 31. So `Background` never limited the guests; it
    slowed only the stop and Softnet's packet path. Lifting the clamp only
    for the stop isn't possible: in a launchd `Background` job, neither
    `setpriority(PRIO_DARWIN_PROCESS, 0, 0)` nor `taskpolicy -B -p` moved
    the threads off priority 4 (tested on macOS 26.5).
12. **The macOS guest agent stopped answering after the power loss.**
    - After the 2026-10-11 restart, `vmctl exec macos` failed with
      `GRPCConnectionPoolError … is the Tart Guest Agent running?` after its
      30 s connect timeout, while `exec` into the Linux VM worked. The guest
      didn't answer ping. Its runner was online on GitHub.
    - The guest log shows launchd spawned the agent at boot
      (18:20:18 guest time) and it never exited. It logged nothing after
      that. No job ran on the fork in that time.
    - `vmctl hold macos` gave up with "still running" after 2.5 minutes.
      `vmctl tart macos stop` and `release` brought the VM back, and `exec`
      worked on the fresh boot.
    - Cause unknown: the known local-vsock wedge (item 6), or the agent
      failing to come up during a boot at very high host load. The playbook
      now checks `vmctl exec macos /usr/bin/true` after every reboot.
13. **The v4.x macOS Rust job relies on what the old runner already had.**
    - It installs Rust 1.92 through `dtolnay/rust-toolchain` with rustup's
      minimal profile and only `llvm-tools`, then runs `cargo fmt --check`
      and `cargo clippy`. On a fresh account that fails: `'cargo-fmt' is not
      installed for the toolchain '1.92-aarch64-apple-darwin'`. The old
      runner's account already had 1.92 with rustfmt and clippy.
    - It also `brew install`s `gmp`, `llvm` and `gnupg` when they're missing.
      Homebrew belongs to `admin`, so `ci` can't. The image had `gmp` and
      `gnupg`; `llvm` was missing.
    - The second attempt passed fmt and failed in clippy's build: `Could not
      find protoc`. The job's Rust action installs protoc on Linux only; on
      macOS it comes from the host's Homebrew `protobuf` (36.2 on the
      Studio).
    - The workspace job runs `cargo llvm-cov nextest` and the wallet job
      `cargo nextest run`, and neither installs nextest. The August runner
      migration recorded the same.
    - Provisioning now installs the formulae (`gmp`, `llvm`, `gnupg`,
      `protobuf`), rustup (pinned), each toolchain in `MAC_RUST_TOOLCHAINS`
      with rustfmt, clippy and llvm-tools, and cargo-nextest 0.9.144 (pinned,
      the version in infra's Linux image). `check macos` verifies them.
    - When those branches move `rust-toolchain.toml`, add the new version to
      `MAC_RUST_TOOLCHAINS` and re-run `install` and `provision macos`. The
      old runner would need the same, by hand.
14. **A timed-out grovedb build leaves a poisoned `target/`.** grovedb's
    build script (v5.0.1, `grovedbg` feature) creates
    `OUT_DIR/grovedbg.zip` before it downloads the zip. When the download
    fails, the empty file stays, and every later build fails the script's
    sha256 check until someone deletes it. That's a grovedb bug, and it
    affects the old persistent runners the same way. Recovery: in the guest,
    `find /Users/ci/actions-runner/_work/*/*/target -path '*/build/grovedb-*/out/grovedbg.zip' -size 0 -delete`
    (or delete `target/`).
15. **`install` stopped silently before writing the plists, from 2026-10-08.**
    `security login-keychain -d user -s login.keychain` exits 1 with no
    message for an account with no GUI login session. Under `set -e` that
    ended `install` in step 4/5, so `/Library/LaunchDaemons` kept its
    10-08 plists and every later plist change (r3's `Standard`) never
    landed. Nobody noticed: the output just ended after "4/5". The call
    isn't needed, since Virtualization uses the default keychain, which
    `install` and `vm-hook` unlock. It's now best-effort, and an ERR trap
    prints the failing line.
16. **The fix for item 15 broke `install` once.** Its comment, inside the
    single-quoted script `install` runs as the VM account, contained an
    apostrophe. That ended the quote: the rest of the script ran in the root
    shell (one failed unlock of root's own keychain, then `set -u` stopped
    it), and the stray quote hid `do_enable` and `do_disable`, so the
    following `reload` failed with "command not found". Nothing else
    changed. `bash -n` passed. The comment now sits outside the quotes.
17. **`vmctl exec` could hang for good when called while a guest boots.**
    `tart exec` has no connect timeout. In the r3 restart test, an exec
    sent during the macOS boot was still waiting 15 minutes later, while
    new execs answered in 0.2 s. `vmctl exec` now runs the bounded probe
    that `provision` uses first (up to 300 s).
