# platform-tart-runners

Run dashpay/platform's Mac-hosted CI runners inside Tart VMs with Softnet
networking. The native macOS runner moves into `platform-macos`. The Linux
`rust-ci` container moves from Colima into `platform-linux`. Neither VM can
reach the Mac, the LAN or the tailnet.

- [HANDOFF.md](HANDOFF.md): start here: what's tested, what infra does next
- [DESIGN.md](DESIGN.md): why, architecture, network policy, validation plan
- [PLAYBOOK.md](PLAYBOOK.md): install on a Mac, validate, cut over, roll back
- `host/`: root installer, `vm-run` (launchd wrapper), `vmctl` (operator tool)
- `linux/`, `macos/`: guest provisioning, checks, registration
- `tests/t2.sh`: network isolation test
- `versions.env`: every pinned input; `host.env.example`: per-host settings
