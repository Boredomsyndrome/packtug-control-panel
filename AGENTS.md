# AGENTS.md — PackTug control-panel

`control-panel/` is a separate git repo from the parent course folder and from `wheeltec-webctl`. The parent `../AGENTS.md` is stale on the robot model and limits; use this file plus the live hardware.

## Commands

- `npm run typecheck` — TypeScript only; no ESLint or test suite.
- `npm run build` — `tsc -b && vite build`; this is the frontend verification. Built files go to `dist/`.
- Frontend development only (not needed for Docker launch): `npm run typecheck`,
  `npm run build`; `npm run dev` serves Vite on `:5173` and proxies `/api` per
  `vite.config.ts` (point it at the Docker hub).
- Server launch (users): `cp .env.example .env.server`, edit `WEBCTL_ROBOTS`,
  then `docker compose up -d --build`; `docker compose ps|logs -f|down`. The
  image runs `webctl.asgi:application` on 8090 and mounts the arm/vision bridge
  in-process (**mock by default**); Python and Node are not required on the host.
- Real arm: build a derived image with `pyniryo==1.1.2` and set
  `PACKTUG_MOCK=0`, `PACKTUG_ARM_HOST`, `PACKTUG_ARM_CONNECT=1` with a reachable
  arm/tunnel — see `docker.md`. Never install pyniryo into `wheeltec`.
- Developer fallback only: native `backend/run_server.sh` / `backend/arm_server.py
  --port 8020`; users launch with Docker.
- Python syntax check (dev only):
  `python3 -m py_compile backend/arm/arm_server.py robot/camera_stream.py`.
- Rebuild the Docker image after Python/frontend changes; there is no reloader.
- `arm/arm_server.py` reads `CAMERA_*` and `WHEELTEC_WEBCTL_URL` directly; it does
  not load `.env`. Pass them through `.env.server`/compose; the tracked `.env` is
  Vite-only (`VITE_MOCK`, `VITE_API_BASE`).
- Legacy teammate pull-mode AGV server (separate checkout/host):
  `cd packtug-control-panel && nohup bash backend/run_server.sh 0.0.0.0 8090 >/tmp/webctl.log 2>&1 &`
  It needs the teammate's venv/local `.env` and must bind `0.0.0.0` on the LAN. Do **not** run it on the same host/port as the fused hub (both default to 8090); the current panel serves `/drive` itself.
- Robot, ONE command, ephemeral (the default path — leaves nothing **that
  start.sh manages** after reboot; a manual repo copy outside the run dir,
  e.g. a copy on the robot's Desktop, is not removed):
  `bash tools/start_robot.sh start [wheeltec@<robot-ip>] [--env-file LOCAL]` from your workstation, or
  `bash robot/start.sh` on the robot (`--arm-link eth0`, `--watchdogs`, `--nav`,
  `--no-camera`, `status`, `logs`, `check`). `--nav` starts SLAM mapping after the
  client; without it navd is enabled but idle until the UI Map button. Stop: `bash robot/stop.sh --purge`. Everything runs out of
  tmpfs (`/run/user/<uid>/packtug`): code copy, logs, pidfiles, ROS logs, maps, lock.
  No systemd unit installed by `start.sh`, no crontab, no autostart, no
  NetworkManager profile (the separate `packtug-clock.service` dead-RTC
  workaround is noted below).
- Ephemeral invariants are machine-checked: `python3 tools/check_ephemeral.py`
  (fails on any `systemctl enable` / crontab write / `/etc` write / autostart /
  `nmcli connection add` in the start path) and `python3 tests/test_ephemeral_run.py`
  (fake robot root; asserts `$HOME` byte-for-byte unchanged and `check` → PASS).
  Run both after touching `robot/start.sh`, `run_client.sh`, `navctl.sh`, `navd.py`,
  `camera_stream.py` or the watchdogs.
- Env redirects the ephemeral path depends on: `PACKTUG_LOG_DIR` (navctl/watchdog/
  realsense logs, default `/tmp`), `WEBCTL_NAV_DIR` (navd/navctl home, default
  `~/robotctl`), `WEBCTL_MAPS_DIR` (maps), `WEBCTL_ENV_FILE` (env the watchdogs read),
  `PACKTUG_RUN` (run dir). Keep them honoured by any new runtime module.
- Do not commit/push unless asked; the working tree is normally dirty. `wheeltec-webctl/` has its own `.git` and is gitignored by this repo.

## Current control path

- The Docker container publishes `:8090`; browse `http://<server-host>:8090/`.
  There is no separate user-facing arm port — the arm bridge is mounted in the
  same process.
- Arm traffic: server → LAN → Jetson `sshd` → UGREEN USB Ethernet →
  arm. Forward in a terminal:
  `ssh -N -L 40001:169.254.200.200:40001 wheeltec@<robot-ip>`
- The UI connection preset **Jetson relay · 127.0.0.1** uses this tunnel. The **Ethernet** preset is for an arm server running on the Jetson (or direct arm Ethernet).
- Before restarting `arm/arm_server.py`, call `POST /api/arm/disconnect` or it may leave a stale arm TCP session. `HostNotReachableException` after a restart usually means the arm service has a stale session; power-cycle the arm controller if a normal reconnect does not clear it.
- Arm link: the legacy persistent `arm-link` profile (169.254.200.1/16,
  autoconnect) was removed on this robot. On the ephemeral path there is no
  profile; re-run `bash robot/start.sh --arm-link eth0` (or use `ip` +
  `ethtool`) if it drops. On a legacy install, `nmcli con down/up arm-link`
  still applies.
- The UGREEN/arm link must be **100 Mb/s full duplex**, not 1 Gb/s autoneg. At
  1 Gb/s it showed 50-75% packet loss and `HostNotReachableException`; forcing
  100 Mb/s restored 0% loss and a stable PyNiryo session. `start.sh
  --arm-link` applies this per boot; `robot/setup_arm_link.sh` is the legacy
  persistent installer. Do not toggle EEE as a fix (it made the link worse).
- Server and robot must be on the same LAN; use `ip -4` / the router client
  list to discover addresses. Do not expose the server port to the internet.

## Fleet / AGV integration

- `wheeltec-webctl/` is the teammate’s **pull-mode** control repo, a separate
  checkout. Do not confuse it with the old rosbridge/push snapshot.
- The AGV UI is the panel's `/drive` route (`src/pages/agv/`). The old teammate
  standalone console at `http://<server-host>:8090/` is legacy/separate and
  conflicts with the fused hub on 8090. Do not re-add our custom `LiveVehicle`
  drive pad; that component and the `/api/vehicle/*/cmd|stop|estop` proxy were
  removed. `/api/vehicle` is Fleet status only.
- Architecture: browser/FastAPI hub (`:8090`) + `robot/client.py` on the Jetson dialing **out**; the robot exposes no ports and uses WebSocket with HTTP long-poll fallback.
- Robot registry and clamps live in `.env.server` (`WEBCTL_ROBOTS=wheeltec:<token>`,
  `MAX_LIN` / `MAX_ROT`); the nested `wheeltec-webctl/.env` is legacy/teammate.
  The matching robot env is `~/.config/wheeltec-robotctl.env`; its
  `WEBCTL_SERVER` is the deployment-specific server URL (`http://<server-host>:8090`).
  Never print, commit, or paste the token. Rotate it if it appears in logs.
- Current (this robot): the run is ephemeral via `bash robot/start.sh`
  (`tools/start_robot.sh` from your workstation); the client is
  `$RUN/robot/client.py` (`<run-dir>/robot/client.py`), not `~/robotctl`.
  Camera upload is disabled (`WEBCTL_CAM_MODE=off`); LiDAR upload is enabled
  (`WEBCTL_SCAN_MODE=auto`) at ~12 Hz.
- Legacy (other robots / old install): `~/robotctl/run_client.sh` + crontab
  `@reboot`; start with
  `ssh wheeltec@<robot-ip> 'nohup setsid bash ~/robotctl/run_client.sh >/tmp/robotctl.log 2>&1 </dev/null &'`.
  Avoid a `pkill -f /home/wheeltec/robotctl/client.py` in the same remote
  command: the pattern can match the SSH shell itself.
- Env: on this robot only `~/.config/wheeltec-robotctl.env` remains. The legacy
  layout also had `~/robotctl/robotctl.env`; that tree is removed by teardown.
  Keep `WEBCTL_ROBOT_ID`, the hub token, and `WEBCTL_NAV=1` valid.
- `watchdog_vpn.sh` parses `WEBCTL_SERVER` from `WEBCTL_ENV_FILE` (or the
  legacy `~/robotctl/robotctl.env`) every 2 min and can bounce the client;
  keep that line valid or the watchdog will treat the hub as unreachable even
  when the UI is otherwise connected.
- The legacy boot-persistent layout is what most robots still carry, and it is
  NOT what `start.sh` does. Footprint that **survives a reboot** there (full table in `ROBOT_SETUP.md` §10): enabled `packtug-camera.service` + `/usr/local` camera watchdog, crontab `@reboot … ~/robotctl/start-all.sh` plus the two watchdog cron lines, `~/robotctl/` (whole `robot/` tree), the `arm-link` NetworkManager profile, and leftovers that only accumulate — `~/robotctl.bak-HHMMSS` (one per `deploy_robot.py` run, now pruned to 2), `~/camera_stream.py`, `/tmp/*.log`, `~/.ros/log`, `~/robotctl/.robotctl.<id>.lock`. Audit or remove with `bash robot/teardown.sh --check` / `bash robot/teardown.sh` (it moves maps to `~/.local/share/packtug/maps`, promotes the newer token to `~/.config/wheeltec-robotctl.env`, then deletes `~/robotctl`; `--wipe-data` drops the maps + deployed env, `--revert-network` also drops `arm-link` and re-enables the factory AP). Do not delete `~/.local/share/packtug/maps` or
  `~/.config/wheeltec-robotctl.env` without asking — they are user data / the
  hub token.
- Only one `backend/run_server.sh` may own the hub (flock); a second process returns 503. When the nested teammate checkout exists, its integration test is
  `wheeltec-webctl/.venv/bin/python -u tools/integration_test.py` (uses fake ports 8100/8111/9103).
- The teammate browser/API has **no browser password**; access control is trusted LAN plus the per-robot token. Do not expose `:8090` publicly.
- The ASGI access log can print the robot token from the WebSocket query string. Do not paste raw server logs into chat/commits; rotate `WEBCTL_ROBOTS` if a token is exposed.
- The old `wheeltec-webctl/backend/robot/bridge.py` push/rosbridge code is not the active path. Use the pull-mode `robot/` client + FastAPI ASGI hub.

## Arm / robot

- Actual arm is a **Ned (Ned1)**, not Ned2; older tooling/docs used the wrong name. Use the live `hardware_version`/joint readings as truth.
- Direct Ethernet address `169.254.200.200`; PyNiryo TCP `40001`; one TCP client at a time. Do not run a second arm server while port `8020` owns it.
- The arm is now connected to the Jetson through a UGREEN RTL8153 USB-Ethernet adapter. The adapter appears as `eth0` or `eth1` depending on boot order; verify with `lsusb` and `ip -br link`. Give it `169.254.200.1/16` and keep it in the same link-local L2 as the arm.
- Tool detection can transiently fail with error `-251 Impossible to set new tool`; retrying **Rescan tool** often restores `GRIPPER_1`. Normal and raw gripper commands are blocked while `tool` is null.
- `POST /api/arm/pose` now exposes a linear Cartesian pose move. It is not a complete autonomous pick sequence; do not treat it as one.
- No hardware E-stop. Speed cap is **20%** (`MAX_VELOCITY_LIMIT`); J1 is a stepper with high reduction and is normally slower than the wrist.
- `MAX_STEP_DEG` was raised to **60°** (the old 15° subdivision is gone); manual commands remain capped at 60° per joint.
- J5 was opened to **+110°** in the bridge and robot-side xacro; robot-side backup: `~/catkin_ws/src/niryo_robot_description/urdf/ned/niryo_ned_param.urdf.xacro.bak-j5-110`. A robot service restart requires recalibration.
- J6 is an XL-320 and is prone to jitter; do not mount the camera or extra payload on J6.
- Collision/overload/`KO` latches a fault; use **Recover to last safe point**, which retracts at 2% to the last confirmed joints. There is no automatic home sweep.
- Saved data is user data: `backend/arm/arm_poses.json` and `backend/arm/arm_sequences.json`; do not wipe. The arm package is importable as `arm.arm_server` (run `uvicorn webctl.asgi:application --app-dir backend` or `python backend/arm/arm_server.py`).
- The coordinate-input autonomous path planner is **not implemented**; do not present it as working.

## Jetson / camera

- The S200 SBC is a **Jetson Orin Nano**, host `wheeltec`, Ubuntu 22.04 `tegra` +
  ROS 2 Humble. Discover its current LAN address with `ip -4` / the router
  client list (DHCP can change); use placeholders in shared docs.
- The Orin's RTC has **no battery**: after a cold boot it can come up in
  2023/1970, so ROS timestamps/logs are wrong. It does not block a LAN
  connection. A one-shot time service may be installed; `start.sh` prints a
  warning when the year is < 2025. Manual fix: `sudo sntp -sS pool.ntp.org`.
- HKU `Wi-Fi.HK via HKU` has client isolation; use a normal LAN SSID or the server-host hotspot, not that SSID.
- Default WHEELTEC credentials/AP are in `../WHEELTEC ROS2 S200 Brushless Mobile Robot.pdf`: AP `WHEELTEC_ORINNANO_HUMBLE`, robot `192.168.0.100`. Do not put passwords in this repo.
- ARM link: the legacy persistent NetworkManager profile `arm-link`
  (169.254.200.1/16, 100 Mb/s full duplex) was removed on this robot. For the
  ephemeral path use `bash robot/start.sh --arm-link eth0` (one boot, no
  profile). `sudo robot/setup_arm_link.sh eth0` is only for a persistent
  legacy install. Confirm with `ip -br link`; the interface may swap between
  `eth0` and `eth1`.
- Camera bridge: on the ephemeral path `start.sh` starts
  `camera_stream.py` from the run dir (D455 RGB, port 8080). The legacy
  boot-persistent unit **`packtug-camera.service`** was removed on this robot;
  `robot/packtug-camera.service` + `sudo robot/setup_camera_service.sh` are
  only for a persistent legacy install (the installer also places
  `~/camera_stream.py`, its ExecStart target). The bridge owns the
  `realsense2_camera` child; do not launch a second realsense node.
- A camera bridge can stay `active` while its frame stream is frozen. Check
  `curl http://127.0.0.1:8080/health`: if `color.age_sec` grows beyond a few
  seconds, restart the bridge (`packtug-camera.service` on a legacy install;
  `start.sh`/`camera_stream.py` on the ephemeral path). QR/vision will
  otherwise keep detecting on a stale snapshot. `robot/setup_camera_watchdog.sh`
  installs a 30 s timer for the legacy service only.
- If `/health` has `color.age_sec: null` and the journal says `No RealSense devices were found`, the D455 USB is unplugged or not enumerated; restarting the service will not help. Reseat the camera; `lsusb` must show `ID 8086:0b5c`.
- D455 is on USB2 (`480M`); the Jetson USB3 root (`Bus 002`, 10000M) has no devices and no accessible USB3 port has been found. Do not claim USB3.
- D455 RGB works at `640x480@15`; D455 depth does **not** produce frames over this USB2 link. The earlier depth data on `/camera` came from the **Orbbec Astra S**, which is used by the S200 navigation stack — do not kill or reconfigure it.
- D455 uses namespace `camera_name:=d455` and topics `/d455/color/...`, `/d455/depth/...` to avoid colliding with Orbbec on `/camera`.
- Mode switch (`/api/camera/mode?value=rgb|depth`) restarts the camera and takes ~10 s. RGB is the working mode; Depth will be blank until a USB3 host or D405 is available.
- `camera_stream.py` also serves color/depth MJPEG, `depth_stats`, and D455 RGB intrinsics at `/camera_info`; the FastAPI proxy must preserve the upstream `Content-Type` including `boundary=frame`, otherwise the browser shows live but no image.
- Start/stop the Jetson bridge with `fuser -k 8080/tcp` or an anchored kill; do not leave an old `camera_stream.py` holding port 8080.
- Camera URLs come from `CAMERA_STREAM_URL`, `CAMERA_DEPTH_URL`,
  `CAMERA_DEPTH_STATS_URL`, `CAMERA_MODE_URL`, `CAMERA_SNAPSHOT_URL`,
  `CAMERA_INFO_URL`; point them at the robot's `http://<robot-ip>:8080/...`.
  `arm_server.py` code defaults to `http://127.0.0.1:8080`, which is only the
  local bridge on the same host. QR clicks submit the exact frozen browser
  frame; `/snapshot` remains the compatibility fallback.
- For the rigid **arm/wrist mount** (eye-in-hand), the Arm UI uses D455 intrinsics and 10–15 stationary views of the fixed 5x7 ChArUco board (`docs/calibration/charuco_5x7_30mm_a4_300dpi.png`, 30 mm squares) to solve `T_tool_camera`, then combines it with the synchronized arm pose and runtime 35 mm QR PnP. Keep the mount and board rigid. Local samples live in `backend/arm/hand_eye_calibration.json` and are user data.
- D455 may be disconnected independently of the Jetson; camera loss must not be presented as an arm/base fault.

## Vision / QR

- The current block has a small QR tag. Full-frame QR detection is unreliable at 640x480; use the manual click or a tight dragged box in the RGB view.
- `POST /api/vision/qr` accepts `x,y,radius` or explicit `roi_x,roi_y,roi_w,roi_h`. ROI detection upscales/thresholds the crop; a tight box around the QR works best. The tag needs roughly 50+ px and must not be occluded by the hand/gripper.
- UI: in the Camera card, click the QR or drag a box around it; the overlay shows the center/corners/angle. The **Vision calibration** card records `(QR pixel → current arm x/y)` **only for a fixed camera**.
- Calibration endpoints: `GET/POST/DELETE /api/vision/calibration`, `POST /api/vision/calibration/point`, `POST /api/vision/calibration/solve`, and `POST /api/vision/map`.
- Fixed-camera calibration requires **6 2D-spread points**, not 4. A 4-point fit with RMSE 0 is mathematically meaningless; the backend rejects points with less than 80 px x-spread, 20 px y-spread, or 40 mm arm x/y spread.
- The legacy fixed-camera 6-point calibration is **not usable**: it solved with roughly **19.7 mm RMSE** and is no longer used by the Arm UI. Do not reuse it after the camera is mounted on the arm. The wrist workflow must still be physically calibrated before QR base coordinates are available.
- No autonomous pick state machine exists yet. `/api/arm/pose` can move linearly, but a test lift was aborted by the robot with a collision/motor-trajectory error. Do not claim automatic pick/place is working.
- Do **not** trust the first calibration of a session: verify the residual with at least 6 points and keep the workspace clear.

## Five-box demo

- `ORD-STACK-5` / `DEMO-BOX` is a fixed paper-box demo, **not** produced by the normal packer. `src/data/demoStack.ts` special-cases it in `AppStore.runPacking`.
- Current layout: four `152 x 85 x 110 mm` boxes on the floor in a 2x2 grid plus one on the back row; `docs/stack-demo-5.md` has the cage coordinates and gripper targets. The back row is intentionally near the cage wall for stability; the top box spans the 9 mm gap at 94% support.
- The demo plan is illustrative; the physical arm still needs eye-in-hand calibration and a pick/place state machine.

## Verification

- Frontend: `npm run typecheck && npm run build`.
- Backend: `docker compose up -d --build`, then exercise `GET /api/health`,
  `GET /api/arm/status`, `GET /api/camera/stream`, and `GET /api/vehicle`
  (proxy to the pull-mode server); `python3 -m py_compile ...` is dev-only.
- AGV: `GET http://<server-host>:8090/api/robot` should report `wheeltec`
  online/transport `ws`; the console is at `http://<server-host>:8090/`.
- Vision: click/drag near the QR, then check `POST /api/vision/qr`; use `GET /api/vision/calibration` and `POST /api/vision/map` only while the camera is fixed.
- Robot ephemerality: `python3 tools/check_ephemeral.py` then
  `python3 tests/test_ephemeral_run.py`, then on the robot
  `bash robot/start.sh start && bash robot/stop.sh --purge && sudo reboot` and
  `bash robot/start.sh check` → must print PASS **for the managed footprint**; a
  manual repo copy elsewhere (e.g. on the robot's Desktop) is not scanned.
- The ephemeral `start.sh` pins each unit's ROS graph to loopback
  (`export ROS_LOCALHOST_ONLY=1` in the generated `ros.sh`). This is deliberate:
  with several interfaces up (wlan0, l4tbr0, …), stock FastDDS can partition the graph
  (the vendor base node was invisible to Nav2 while `/scan` was fine). Do not
  remove it unless an external ROS consumer is added on the same graph; if one
  is, set the same env for base/lidar/client/navctl/camera and reboot clean.
- Nav/Autonomy: `--nav` (or the UI 🗺 Map button) starts SLAM; 📍 Save point now waits up to 15s for map TF and recycles a pre-SLAM tf2_echo, and auto-starts mapping if the nav plane is idle. A route still needs a saved map (`stack-on`).
- Hardware verification is manual; there is no automated arm, vision, or camera test suite. Always keep the workspace clear and a hand on the power switch.
