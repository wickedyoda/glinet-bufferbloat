# glinet-bufferbloat

Check for and fix bufferbloat on GL.iNet routers running firmware **4.8.x – 4.11.x**.

Bufferbloat is latency that appears only when the connection is busy: pings are
fine when idle, then jump from 5 ms to 80 ms while someone is uploading or
downloading. The fix is Smart Queue Management — SQM with the `cake` qdisc —
which makes the router queue packets fairly and cap its own send rate just
below the real link rate.

## What is in this repo

| File | What it is |
| --- | --- |
| `glinet-bufferbloat.sh` | The SQM/bufferbloat script: `check`, `test`, `fix`, `revert`, `doctor`, and a guided `wizard`. MIT. |
| `glinet-vlan-qos.sh` | Per-VLAN QoS engine (HTB tree with cake leaves, one class per bridge, fwmark via nftables), merged from [Glinet-Bandwidth-script](https://github.com/wickedyoda/Glinet-Bandwidth-script). GPL-3.0. |
| `glinet-vlan-qos-setup.sh` | Setup wizard for the per-VLAN engine. GPL-3.0. |
| `install.sh` | Verifies checksums and installs the per-VLAN engine to `/usr/local/sbin`. GPL-3.0. |
| `checksums.txt` | SHA-256 of the two installable per-VLAN scripts. |
| `tests/sandbox.sh` | 53 checks for `glinet-bufferbloat.sh` against a fake router. |
| `tests/smoke.sh` | Router-free checks for the per-VLAN scripts, run in `openwrt/rootfs` containers. |

## Guided wizard

Run with no arguments on a terminal (or `./glinet-bufferbloat.sh wizard`). It is
written for someone who has never heard of a qdisc: plain words, the screen
clears between steps, each step is explained before it happens, and every page
waits for Enter so you can read it at your own pace.

- 1/7 what the problem is (bufferbloat in everyday terms) and how the fix works
- 2/7 a look at the router, translated to plain sentences ("Smart queue feature:
  installed but switched OFF"), nothing changed
- 3/7 optional ~20 s test: ping when idle vs while downloading, with how to read
  the numbers; can be skipped
- 4/7 choice: simple (smart queue for the whole connection) · advanced (per-VLAN
  tool) · stop
- 5/7 your internet speed: type `90` for 90 Mbit/s or `90000` for kbit/s; a bad
  answer is explained and asked again; 90 % suggestion from link speed if known
- 6/7 plain summary of what will change, the technical preview, and a Y/n
  question — nothing on the router changes until you answer yes
- 7/7 checks the result and tells you in one sentence whether the line is now
  protected, then the three commands worth remembering (revert, check, test)

`fix` itself narrates its five stages too. `check`'s own output stays technical
for scripts and CI.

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

Probed read-only on the routers below, all on firmware **4.11.0**
(OpenWrt 25.12-SNAPSHOT, kernel 6.12.94, `apk`, `sch_cake` + `ifb` built in),
and written to tolerate the older range:

| Unit | SoC | WAN device | SQM state found |
| --- | --- | --- | --- |
| GL-BE14000 (Flint 4) | MT7988A | `eth2`, 1000 Mb/s | `gl-sdk4-sqm` + `sqm-scripts` 1.7.2 installed; service and `wan` queue both `enabled=0`; rates pre-filled 987000/893000 kbit |
| GL-VB7200BE (Velica 7 main) | MT7988D | `eth1`, 2500 Mb/s | installed; service and `wan` queue `enabled=0`; rates **0** (so `fix` needs `--upload` or a working `ethtool`); `cake-autorate` config present (`enabled=0`); root qdisc left as `htb` by GL's QoS |
| GL-VB3600BE (Velica 7 node ×2) | MT7987B | none (mesh node) | **SQM not installed at all** — but `sqm-scripts-1.7.2-r1` and `kmod-sched-cake-6.12.94-r1` are in its apk feed, so `fix` installs them |

And one older unit, which is a different animal:

| Unit | SoC | OS | What is there |
| --- | --- | --- | --- |
| GL-E5800 (Mudi) | Qualcomm SDXPINN | **4.10.4** / OpenWrt 23.05.4 / kernel 5.15.170 / **opkg at `/bin/opkg`** | SQM installed (`/etc/init.d/sqm` enroled as `S50sqm`); config is a single `sqm.eth1` queue bound to `br-lan`, **disabled**, rates 0; `sqm.@service[0]` holds only `inited`; no `network.interface.wan` in ubus at all — the WAN is cellular `rmnet_data0` via the default route |

What that means for the script:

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
- **GL's QoS toggle is `qos.general.enable`**, not `enabled` (seen on both the
  BE14000 and the VB7200BE); `check` matches either spelling. On MediaTek
  models GL's QoS leaves an `htb` root qdisc on the WAN even when disabled,
  so `tc` showing `htb` there does not mean QoS is running — the uci key
  does.
- **Nodes without SQM** (VB3600BE) report exit 4; `fix` installs
  `sqm-scripts` + `kmod-sched-cake` from the apk feed and configures a `wan`
  queue. On a mesh node there is no WAN of its own, so `fix` refuses when the
  resolved device is a bridge (`br-lan`, …) — SQM belongs on the gateway.
- **4.10.x (Mudi) has a thinner service section.** `sqm.@service[0]` exists
  but carries only `inited`; `enabled`, `qdisc` and the rates live on the
  queue alone. `check` therefore treats the service section as meaningful
  only when it actually has `enabled` or `qdisc` (4.11+), and `fix` on a
  4.10 box writes queue keys only — no invented `@service` keys the GL UI
  never sets.
- **The WAN device comes from the running state, not the config.** Order is
  `ubus network.interface.wan` → default route (`ip route`, skipping
  `tailscale*`/`lo`) → `uci network.wan.device`. On the Mudi there is no
  `network.interface.wan` object and `network.wan.device` is `eth0` while the
  real egress is `rmnet_data0`; the default route is the only honest source.
- **`opkg` may live only at `/bin/opkg`** (Mudi did) — package detection
  probes the absolute paths as well as `PATH`.
- **Cellular WAN has no useful `ethtool` speed**, so on the Mudi a rate must be
  passed: `fix --upload 30000` (modem upload varies with signal).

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

## Per-VLAN bandwidth priority

The engine from [Glinet-Bandwidth-script](https://github.com/wickedyoda/Glinet-Bandwidth-script)
lives here now: WAN-rooted HTB with a cake leaf per bridge so LAN, IoT, guest and
Tailscale each get their own share and priority (egress only, no IFB). Install
and use:

```sh
sh install.sh                    # verifies checksums, installs to /usr/local/sbin
glinet-vlan-qos-setup.sh         # wizard: writes /etc/gl-qos-vlan.conf
glinet-vlan-qos.sh start         # apply
glinet-vlan-qos.sh status        # model, WAN, classes, nft rules
glinet-vlan-qos.sh stop          # idempotent undo
glinet-vlan-qos.sh detect        # what model was seen in /etc/board.json
```

Models recognised by detection: Flint 2/3/3e/4, Slate 7 / 7 Pro, Beryl 7, and
now Velica 7 (`gl-vb7200be`), Velica 7 node (`gl-vb3600be`) and Mudi E5800
(`qcom,sdxpinn-idp`). An unknown model is named and shaping still runs.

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

`glinet-bufferbloat.sh` and its tests: MIT (see [LICENSE](LICENSE)).

`glinet-vlan-qos.sh`, `glinet-vlan-qos-setup.sh`, `install.sh`, `checksums.txt`
and `tests/smoke.sh` are GPL-3.0, carried over from Glinet-Bandwidth-script
(see [LICENSE-GPL-3.0](LICENSE-GPL-3.0)).
