# MeshCom QEMU stack — overview & run guide

Run the **real MeshCom firmware** under QEMU and exercise it end-to-end: web UI,
GPS (host gpsd or synthetic fixtures), and — with a 433 MHz radio — real
TX/RX against a physical T-Deck, via the bridge and daemon.

```
                      scripts/gps-relay.py
   u-blox → host gpsd ───────────────────────┐  (UART1 Unix socket, .run/)
                                              ▼
   T-Deck ⇄ 433 MHz ⇄ LoRaHAM daemon ⇄ meshcom-loraham-bridge ⇄ QEMU MeshCom ── web UI :18083
                       (real radio)     (loopback :7000, HMAC)   (extradio-gpsd)   net-console :12323
```

## Repos

| Component | Local path | Repo |
|---|---|---|
| QEMU runner (this) | `meshcom-qemu-raspi` | https://github.com/makrohard/meshcom-qemu-raspi |
| MeshCom firmware | fetched by `scripts/setup.sh` into `.work/` at the pinned commit (`DEFAULT_REF`) | https://github.com/icssw-org/MeshCom-Firmware |
| Bridge | `meshcom-loraham-bridge` | https://github.com/makrohard/meshcom-loraham-bridge |
| LoRaHAM daemon | `LoRaHAM_Daemon/loraham_daemon` | https://github.com/makrohard/LoRaHAM_Daemon |

Paths below assume the repos live under `~/src`. The overlay never modifies
the other repos; it builds the firmware in a disposable `.work/` tree.

## Prerequisites

- **Always:** PlatformIO Core (`pio`), the Espressif `qemu-system-xtensa`, `libslirp0`, `python3`; `socat` for `run.sh --xr-redirect`.
- **For real RF only:** a 433 MHz radio [the daemon supports](https://github.com/makrohard/LoRaHAM_Daemon#hardware), the built bridge (`meshcom-loraham-bridge/build/`), and the built daemon (`loraham_daemon`).
- **For real GPS only:** a u-blox on `/dev/ttyACM0` owned by host gpsd — see [docs/gpsd-host-setup.md](docs/gpsd-host-setup.md). Synthetic fixtures need none of this.

---

## A) Minimal: web UI + GPS, no RF

GPS-only target with a synthetic fix. No daemon, bridge, gpsd, or radio needed.

```bash
cd ~/src/meshcom-qemu-raspi
scripts/setup.sh
scripts/apply-overlay.sh
scripts/prepare-openeth.sh
scripts/build.sh --env qemu-headless-gpsd

# terminal 1 — feed a synthetic fix (fictional 48°N 12°E) FIRST: GPS init is one-shot,
# so NMEA must be flowing when the node boots; the relay waits for the socket.
python3 scripts/gps-relay.py --mode fixture \
        --fixture fixtures/gps/valid_fix.nmea --uart .run/gps-uart1.sock --rate 5 --loop

# terminal 2 — boot the node (creates .run/gps-uart1.sock)
scripts/run.sh --env qemu-headless-gpsd
```

A first start provisions the node and restarts it once (README, *Provisioning*). Open
**http://127.0.0.1:18083/** (net-console on `127.0.0.1:12323`). Stop with `scripts/stop.sh`.

---

## B) Full stack: GPS + real 433 MHz RF (daemon + bridge + T-Deck)

Run each block in its own terminal; start them in this order.

```bash
# 1) LoRaHAM daemon — owns the 433 MHz radio; --hw names the board
mkdir -p ~/loraham-run && chmod 700 ~/loraham-run
cd ~/src/LoRaHAM_Daemon/loraham_daemon
LORAHAM_SOCKET_DIR=~/loraham-run LORAHAM_RUNTIME_DIR=~/loraham-run \
  ./loraham_daemon --radio 433 --hw loraham
```

```bash
# 2) Shared HMAC secret (kept OUT of git) — used by the firmware build AND the bridge
(umask 077; printf '%s' "$(openssl rand -hex 16)" > ~/loraham-run/xr_pw)
```

```bash
# 3) Build the GPS + external-radio firmware, bound to the bridge endpoint + secret
cd ~/src/meshcom-qemu-raspi
scripts/setup.sh
scripts/apply-overlay.sh
scripts/prepare-openeth.sh
XR_HOST=10.0.2.2 XR_PORT=7000 XR_PASSWORD="$(cat ~/loraham-run/xr_pw)" \
  scripts/build.sh --env qemu-headless-extradio-gpsd
```

```bash
# 4) Bridge — loopback only, HMAC, real-radio backend (needs the daemon's sockets)
cd ~/src/meshcom-loraham-bridge
./build/meshcom-loraham-bridge --bind 127.0.0.1 --port 7000 \
        --backend loraham --max-power 14 --password-file ~/loraham-run/xr_pw \
        --data-socket ~/loraham-run/lora433f.sock --conf-socket ~/loraham-run/loraconf433.sock
```

```bash
# 5) GPS relay — start it BEFORE the node. The firmware's GPS init is one-shot, so
#    NMEA must already be flowing when the node boots; the relay waits for the UART
#    socket (created by run.sh) with backoff, so launching it first is fine. Pick ONE:
cd ~/src/meshcom-qemu-raspi
#  a) synthetic fix (no receiver):
python3 scripts/gps-relay.py --mode fixture \
        --fixture fixtures/gps/valid_fix.nmea --uart .run/gps-uart1.sock --rate 5 --loop
#  b) real u-blox (after docs/gpsd-host-setup.md assigns the device to gpsd):
# python3 scripts/gps-relay.py --mode gpsd --gpsd 127.0.0.1:2947 --uart .run/gps-uart1.sock
```

```bash
# 6) Boot the node (10.0.2.2 is QEMU's host route to the loopback bridge)
cd ~/src/meshcom-qemu-raspi
scripts/run.sh --env qemu-headless-extradio-gpsd
```

Open **http://127.0.0.1:18083/**. Expected: bridge logs `configured; radio ready`, the
guest gets a GPS fix (`src=[GPS]` in the UI), and messages flow to/from the T-Deck.

**The T-Deck must use the same radio channel** as the node, or they won't interoperate:
`433.175 MHz, BW 250 kHz, SF 11, CR 6, sync 0x2B`.

### Bring the stack down

```bash
cd ~/src/meshcom-qemu-raspi && scripts/stop.sh   # node (+ removes the UART socket)
# stop the relay, the bridge, then the daemon (Ctrl-C in each terminal)
rm -f ~/loraham-run/xr_pw                         # discard the HMAC secret
scripts/clean.sh                                  # remove .work/ and .run/
```

## Changing settings

Change node settings over the **net-console**, not the web GUI. Connect to the
host-forwarded console and use `--` commands:

```bash
nc 127.0.0.1 12323          # or: socat - TCP:127.0.0.1:12323
--help                      # list all commands
--setcall OE1XYZ-7          # callsign (format-checked)
--txpower 14                # TX power in dBm, 0..22, never above the bridge's --max-power
--pos                       # show position; --info shows the current config
```

Settings are stored in flash (NVS) and **survive restarts and rebuilds**: `run.sh` runs QEMU on a node
image (`.state/node-flash.bin`, or `--node-image <path>`), not on the build output, and carries the node's
NVS into a new build when its partition table is unchanged (`scripts/node-image.sh`). A build with a
different partition table starts from defaults, and says so. The node's MAC, and with it its MeshCom node ID, is
`<node image>.efuse` (created once, `scripts/node-efuse.sh`). Delete the image, its `.efuse` and its
`.provisioned` marker to reset the node.

> The web UI's **Save** does not round-trip under QEMU: the value usually *is* applied
> and saved server-side, but the page can't show it (the HTTP response is lost under
> emulation). Use the net-console, or reload the page to confirm a change.

## Notes

- **The bridge puts the daemon in MANAGED TX mode** at every connect: the daemon listens before it sends, and
  a frame that finds the channel busy for too long is not sent (`CHANNEL_BUSY`).
- **Start the GPS relay before the node** — the firmware's GPS init is one-shot, so NMEA
  must be flowing when it runs (the relay waits for the UART socket, so launch it first).
- **TX power starts at 14 dBm** (`overlay/variants/qemu-headless/configuration.h`); `--txpower` takes 0..22
  (at a maximum of 20 the firmware v4.41a.12.24 refuses 18 and 19, as on an SX127x). The
  node's stored TX power is sent at XR connect and re-synced after a runtime `--txpower` change, and
  the daemon refuses a CONFIGURE outside its radio's range: SX127x 2..17 (17 is the PA_BOOST maximum; below 2 the chip
  drives RFO, not the antenna pin), 20 only with the daemon's high-power grant; SX1262 all of the bridge's 0..20. The bridge
  refuses a power above its `--max-power`, which is 20 at most. A refused node has no radio until a valid power is set.
- **gpsd stays loopback-only**; the relay only reads `127.0.0.1:2947` or a fixture and
  never touches `/dev/ttyACM0`. Fixtures are synthetic; never commit real coordinates.
- **Spectrum scan is not available under QEMU** — it sweeps RSSI off a local SX126x chip
  the emulated node doesn't have (and the external-radio path can't carry a chip-level
  scan). The page answers after about 10 s without a scan.
