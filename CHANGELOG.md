# Changelog

## 1.1.0 — Mudi 4.10.4 and fleet-wide fixes

- Wan device resolution: default route now outranks `uci network.wan.device`
  (only `ubus` is ahead of it). The Mudi 4.10.4 has no
  `network.interface.wan` and a config device of `eth0` while the real egress
  is the cellular `rmnet_data0`; previous order picked `eth0`.
- 4.10 `sqm.@service[0]` holds only `inited`: `sqm_gl_service` now requires
  `enabled` or `qdisc` on the service section before `check` reports on it or
  `fix` writes to it, so no keys are invented that the GL UI never sets.
- `fix` refuses when the resolved device is a bridge (`br-lan`, …): a mesh
  node is not a gateway.
- Package detection probes `/usr/bin/opkg` as well as `/bin/opkg` (Mudi's
  opkg is only at `/bin/opkg` and not on the ssh PATH).
- `check` wording for missing SQM covers 4.9+ mesh nodes too.
- Probe data for GL-E5800 (Mudi 4.10.4, Qualcomm SDXPINN, opkg, cellular WAN)
  recorded in the README.
- Sandbox: 44 checks, including the Mudi layout, the bridge refusal, and a
  stub-`uci` quoting bug of its own (`show` now quotes option values).

## 1.0.1 — data from the Velica 7 kit

- QoS detection fixed: GL firmware writes `qos.general.enable`, not
  `enabled`; `check` now matches both (found on the VB7200BE).
- Documented the probe results from four 4.11.0 units: GL-BE14000 (WAN
  `eth2`), GL-VB7200BE (WAN `eth1` @2500 Mb/s, both rates at 0), and two
  GL-VB3600BE nodes that ship without SQM but have `sqm-scripts` in their
  apk feed.
- Sandbox: new case for QoS enabled via `qos.general.enable`.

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
