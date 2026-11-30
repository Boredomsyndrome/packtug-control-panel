# PackTug control panel — Setup Guide (zero → fleet driving)

> **The server is launched with Docker** — `docker compose up -d --build`
> (see `docker.md`). uvicorn ASGI `0.0.0.0:8090`, secrets in `.env.server`.
> Live endpoints + full wire reference: **`docs/API.md`**. LAN/port setup:
> **`docs/ACCESS.md`**.

> **Current default is ephemeral:** `README.md` → *Run the robot* and
> `ROBOT_SETUP.md` §5a use `tools/start_robot.sh` / `robot/start.sh` (tmpfs,
> nothing installed). The older persistent `~/packtug-control-panel` copy on
> the robot described in §2 still works, but it survives reboots and must be
> removed with `robot/teardown.sh`.

One ordered procedure: server first, robots second, verify, drive.
Architecture background → `README.md`; exhaustive robot-side detail
(power safety, factory recovery, ROS2 checks) → `ROBOT_SETUP.md`.

Time budget: ~15 min first robot (10 min more each extra robot), all commands
copy-pasteable. Two machines involved:

| | runs | address |
|---|---|---|
| **Server host** (Docker) | FastAPI hub (the ONLY server) | `:8090` on the shared network |
| **Each robot** | ROS2 base driver + `robot/client.py` | nothing — it calls OUT |

Both must end up on the SAME LAN/Wi-Fi: your router's LAN, or the **server
host's hotspot** (for school demos — no internet needed; GNOME hotspots give
the host `10.42.0.1`).

---

## Part 1 — Server (Docker)

### 1.1 Install Docker and launch (once)

Install Docker Engine + Compose v2 (Docker Desktop on Mac/Windows; on a Linux
host: `curl -fsSL https://get.docker.com | sh`), then:

```bash
cd packtug-control-panel     # wherever you checked out the repo
docker compose version      # must report v2
cp .env.example .env.server && chmod 600 .env.server
docker compose up -d --build
docker compose ps
```

Python and Node are **not** required on the host: the Docker build installs the
backend deps and compiles the SPA in a Node stage. The image is mock-arm by
default; a real Ned1 needs a derived image (see `docker.md`).

### 1.2 Register the fleet in `.env.server`

Generate one random token per robot:

```bash
openssl rand -hex 24
```

```ini
# .env.server
WEBCTL_ROBOTS="s2000-1:<tokenA>,s2000-2:<tokenB>"   # id:token, comma-separated
MAX_LIN=0.5            # m/s hard clamp (server-side, always)
MAX_ROT=0.7            # rad/s hard clamp
CMD_TIMEOUT=0.5        # held cmd older than this -> zero served
# v3.2: browser password removed — network trust (LAN) only.
```

Keep the token list handy — each robot gets exactly one `id:token` pair.

### 1.3 Self-test before touching hardware

```bash
curl -s http://127.0.0.1:8090/api/health     # {"status":"ok",...}
docker inspect --format '{{.State.Health.Status}}' webctl   # healthy
docker compose ps
```

Developer-only test suites (require a local Python env, not needed to launch
the Docker server): `tools/integration_test.py`, `tests/`.

### 1.4 Decide the shared network, note the server IP

* **Server host hotspot (backup):** turn it on; robots join it like any WiFi;
  server address is `http://10.42.0.1:8090` (other hotspots: check `ip a`).
* **Router LAN (home wifi):** give the server host a **DHCP reservation** in the
  router so its address never changes → that's `WEBCTL_SERVER` for all robots.

### 1.5 Keep exactly ONE server container

```bash
docker compose ps              # one webctl container, health "healthy"
docker compose logs -f webctl  # follow the ASGI/WS log
docker compose down            # stop (the webctl-data volume survives)
```

`docker compose up -d --build` starts the ASGI app on uvicorn — the WebSocket
mode with low-latency commands/camera. The single-container/flock design means a
second server answers 503: keep one container instead of running two.

---

## Part 2 — Each robot (repeat per robot)

Details + first-time-only steps: `ROBOT_SETUP.md` §1–§6. Condensed:

### 2.1 Power-on check (every session)

Physical e-stop pressed → battery 25–29 V (charge below ~24 V) → wheels clear
of the ground/cable until first drive. Release e-stop only when ready.

### 2.2 Get onto the shell (first time only, via the factory hotspot)

Join hotspot `WHEELTEC_CAR_…` from a workstation (password per kit manual,
often `dongguan`), then `ssh wheeltec@192.168.0.100`. Later visits:
`ssh wheeltec@<robot-ip>`.

```bash
# Install: copy only robot/ (never .env.server/.env/secrets) onto the robot
ssh wheeltec@192.168.0.100 'mkdir -p ~/packtug-control-panel'   # first time via AP
scp -r ~/packtug-control-panel/robot wheeltec@192.168.0.100:~/packtug-control-panel/
# or, after it's on the LAN once:
ssh wheeltec@<robot-ip> 'mkdir -p ~/packtug-control-panel'
rsync -a ~/packtug-control-panel/robot/ wheeltec@<robot-ip>:~/packtug-control-panel/robot/
```

### 2.3 Hotspot OFF → join the server WiFi (persists across reboots)

```bash
cd ~/packtug-control-panel
sudo bash robot/wifi_join.sh "<YOUR_SSID>" '<PSK>'
```

The script joins as a client (autoconnect, top priority) and disables every
AP-mode NetworkManager profile. Note the robot IP it prints. Revert anytime:
`nmcli connection modify "<AP name>" connection.autoconnect yes && reboot`.

### 2.4 Base driver (the STM32 bridge) — verify running

```bash
source /opt/ros/humble/setup.bash
[ -f ~/wheeltec_robot/install/setup.bash ] && source ~/wheeltec_robot/install/setup.bash
ros2 launch turn_on_wheeltec_robot turn_on_wheeltec_robot.launch.py   # or your kit's bringup
# second terminal:
ros2 topic echo /PowerVoltage --once      # a voltage prints => MCU link OK
```

Autostart this on boot too (ROBOT_SETUP.md §4/§5); the client retries
forever, so start order never matters.

### 2.5 Start the robot stack (once) — ZERO installs on the robot

**The robot has no internet access, so nothing is ever apt/pip-installed on
it.** `client.py` runs on the Python 3 standard library alone (its
WebSocket is hand-rolled over raw sockets); `rclpy`/`cv2` come straight
from the WHEELTEC image. Copying the folder in 2.2 was the entire deploy.

```bash
mkdir -p ~/.config
cp ~/packtug-control-panel/robot/robotctl.env.example ~/.config/wheeltec-robotctl.env
chmod 600 ~/.config/wheeltec-robotctl.env
nano ~/.config/wheeltec-robotctl.env     # the values that matter:
#   WEBCTL_SERVER=http://<server-lan-ip>:8090  server host from 1.4
#   WEBCTL_ROBOT_ID=s2000-1                    must match a WEBCTL_ROBOTS entry
#   WEBCTL_ROBOT_TOKEN=<token>                 ...and its token
#   WEBCTL_WATCHDOG=1.0                        no contact this long -> motors zero
#   WEBCTL_CAM_MODE=auto                       camera per ROBOT_SETUP.md §6 (optional)
# Start (from the repo copy on the robot):
bash ~/packtug-control-panel/robot/start.sh --nav
# want: websocket up -> ws://<server-lan-ip>:8090/ws/robotctl/s2000-1
```

`start.sh` copies the code to tmpfs and runs every unit; nothing is installed.
The legacy `~/robotctl/run_client.sh` + autostart/systemd layout is only for
old persistent installs (see `ROBOT_SETUP.md` §10).

---

## Part 3 — First drive

1. On the robot, confirm the link itself:

   ```bash
   curl -su "s2000-1:<tokenA>" "http://<server-lan-ip>:8090/robotctl/s2000-1/cmd?wait=0"
   # {"ok": true, "vx": 0.0, ...} = robot reaches server
   ```

2. Open `http://<server-lan-ip>:8090` in a browser (phone on same LAN works too).
   The robot's chip turns **green ≤ 2 s**, transport shows `ws`, battery
   voltage appears.
3. Wheels in the air → press ▲ → wheel spins → release → stops within ~0.5 s.
4. Yank the robot's WiFi / close the tab → chip red, and it already stopped
   on its own within ~1 s via the onboard watchdog.
5. Add robot #2: just repeat Part 2 with `s2000-2:<tokenB>`. Two chips, two
   robots, one page — select a chip to switch; commands never cross.

**Demo day:** batteries ≥25 V, e-stops reachable, one server only, power-cycle
each robot beforehand (chip must go green by itself ≤90 s), integration test
green before packing (README §C).

---

## Troubleshooting quick table

| symptom | fix |
|---|---|
| chip stays red / OFFLINE | `bash robot/start.sh logs client` → connection refused = wrong `WEBCTL_SERVER`/server down; 401 / ws handshake refused = token mismatch vs `.env.server` |
| joined WiFi but no IP | router DHCP/captive portal — use the server host's hotspot or a normal LAN |
| drives ~1 s then stops | browser tab unfocused/hidden → heartbeat stopped (safety feature, focus the tab) |
| UI drives, motors silent | base driver (§2.4) not running, or MCU serial down (`ls -l /dev/wheeltec_controller*`) |
| camera "unavailable" | no source resolved on that robot (`WEBCTL_CAM_MODE`, client log lists ros/cv2/mjpeg attempts) — driving unaffected |
| 503 "does not own" | two server containers/processes; keep one (`docker compose ps`, stop extras) |

## Reverting / starting over

* Robot side: `ROBOT_SETUP.md` §10 — one unit, one env file, one WiFi profile;
  STM32 never touched, stock `teleop_twist_keyboard` still works.
* Server: `.env.server` is the only secret state; delete and re-copy `.env.example`.
* Old hotspot workflow kept for archaeology: git tag `v1-baseline`.
