# Changelog

## 1.0.0 — initial release

- `check`: reports firmware, WAN device, SQM state (GL service section and
  per-device queue), the live tc qdisc, Network Acceleration and QoS
  conflicts, and a verdict with a distinct exit code for each state.
- `test`: latency-under-load measurement (idle vs loaded ping while
  downloading), with the router-CPU caveat documented.
- `fix`: enables SQM with cake on the WAN interface. Handles both firmware
  layouts: the 4.9+ two-level `@service` + `queue` config, and 4.8.x where
  `sqm-scripts` is installed with opkg first. Clears Network Acceleration.
  Backs up the config first.
- `revert`: restores the configuration saved by the last fix.
- `doctor`: raw environment dump for bug reports.
- Verified read-only against a live GL.iNet 4.11.0 (OpenWrt 25.12-SNAPSHOT,
  kernel 6.12.94, apk, gl-sdk4-sqm, sqm-scripts 1.7.2, WAN eth2).
- Sandbox test suite (31 checks) and CI: shellcheck, actionlint, gitleaks,
  zizmor.
