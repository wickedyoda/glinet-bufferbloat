# glinet-bufferbloat

Check for and fix bufferbloat on GL.iNet routers running firmware **4.8.x – 4.11.x**.

Bufferbloat is latency that appears only when the connection is busy: pings are
fine when idle, then jump from 5 ms to 80 ms while someone is uploading or
downloading. The fix is Smart Queue Management — SQM with the `cake` qdisc —
which makes the router queue packets fairly and cap its own send rate just
below the real link rate.

## Quick start

On the router (SSH, root):

```sh
wget -qO /root/glinet-bufferbloat.sh \
  https://raw.githubusercontent.com/wickedyoda/glinet-bufferbloat/main/glinet-bufferbloat.sh
chmod +x /root/glinet-bufferbloat.sh

/root/glinet-bufferbloat.sh check          # what is the state, and the verdict
/root/glinet-bufferbloat.sh --dry-run fix  # see what it would change
/root/glinet-bufferbloat.sh fix --upload 90000   # kbit/s, ~90% of your upload
```

`--upload` is kbit/s (90000 = 90 Mbit). If a rate is already configured it is
kept; if none is configured the script tries 90% of the link speed reported by
`ethtool`, and otherwise asks you for one. `--download` is optional and
defaults to 0 (do not shape ingress) — GL.iNet's own guidance is that upload is
where a home connection buffers, and that ingress shaping often costs speed
without helping.

To undo:

```sh
/root/glinet-bufferbloat.sh revert
```

`fix` copies `/etc/config/sqm`, `/etc/config/firewall` and `/etc/config/qos`
into `/etc/glinet-bufferbloat/<timestamp>/` first, and `revert` restores that
copy and restarts the service.

## Commands

| Command | What it does |
| --- | --- |
| `check` (default) | Reports firmware, WAN device, SQM state, the live `tc` qdisc, acceleration/QoS conflicts, and a verdict. |
| `test` | Measures idle vs loaded ping and prints the delta. |
| `fix` | Enables SQM (cake) for the WAN interface, disabling Network Acceleration. |
| `revert` | Restores the configuration saved by the last `fix`. |
| `doctor` | Dumps the raw environment (`tc`, `uci show sqm`, modules) for a bug report. |

Exit codes: `0` healthy, `1` problem found (bloat in `test`), `2` usage or
environment error, `3` SQM present but not shaping, `4` no SQM installed.

## What it knows about firmware 4.8 – 4.11

Verified against a live GL.iNet router on **4.11.0** (OpenWrt 25.12-SNAPSHOT,
kernel 6.12.94, `apk`, `gl-sdk4-sqm` + `sqm-scripts` 1.7.2, cake module built
in), and written to tolerate the older range:

- **4.8.x has no built-in SQM.** It is opkg-based (OpenWrt 23.05 on most
  models) and `luci-app-sqm` / `sqm-scripts` have to be installed. `fix` does
  that with `opkg`, then writes a single `queue` section.
- **4.9+ ships SQM in the admin panel** (Flow Control → SQM). Its configuration
  has *two* levels: `sqm.@service[0]` holds `enabled`, `qdisc`, `upload`,
  `download`, and a per-device `queue` section (`sqm.wan` on 4.11) is derived
  from it by GL's hotplug worker. `fix` updates both, so the admin panel and
  the running service agree.
- **The queue section is found by matching the WAN device, not by name.** On
  the 4.11.0 test device the WAN device is `eth2` while the queue is called
  `wan`; on other models the queue takes the interface name. Matching on
  `interface` works on both.
- **4.11+ runs `apk` (OpenWrt 25.12); 4.8–4.10 run `opkg`.** The script picks
  whichever binary exists.
- **SQM cannot work with Network Acceleration or with QoS.** `check` flags
  both; `fix` clears `flow_offloading`, `flow_offloading_hw` and
  `nss_offloading` under `firewall.@defaults[0]` (the NSS flag is present on
  Qualcomm models). The admin panel does the same when SQM is switched on in
  4.9+.

## Measuring honestly

`test` generates load from the host it runs on and pings while that load is
running:

```sh
/root/glinet-bufferbloat.sh test --seconds 10 --streams 4
/root/glinet-bufferbloat.sh test --target 8.8.8.8 --url https://example.org/big.bin
```

Two caveats, stated plainly because they decide whether the number means
anything:

1. **On a fast link, the router cannot saturate it.** A router CPU downloading
   at 300 Mbit on a 1 Gbit line never fills the line, so no buffer forms and
   the test reports "no bufferbloat" even if the link bloats for a real client.
   Run `test` from a wired LAN client for a real verdict; the router run is for
   a quick look and for slow links where the router can fill it.
2. **The default download URL is Cloudflare's speed-test endpoint**; it is
   configurable with `--url` because a busy or blocked endpoint measures that,
   not your connection.

Thresholds: `+5 ms` or less is clean, `+5` to `+30` is mild, above `+30 ms` is
bufferbloat.

## Notes

- SQM is CPU work. On a very fast connection it can reduce peak throughput;
  that is the trade. If the link is fast and never congested, the honest
  answer is often to leave SQM off.
- Multi-WAN / failover (`kmwan`) and tethering queues are left untouched.
- Packet overhead/MPU tuning is not set by `fix` (defaults are fine for
  Ethernet); `either` cake options can be added by hand if you know your
  link's overhead.

## Testing

```sh
sh tests/sandbox.sh
```

31 checks against a fake router: stubbed `uci`, `tc`, `ubus`, `ping`, package
manager and init script under a temp root. It covers the enabled / disabled /
acceleration-conflict / no-SQM verdicts, dry-run leaving uci untouched, the
exact keys `fix` writes, service restart, backup and revert, the 4.8 opkg
install path, and the latency-under-load arithmetic. CI runs shellcheck,
actionlint, gitleaks, zizmor and this suite on every push and pull request.

## License

MIT
