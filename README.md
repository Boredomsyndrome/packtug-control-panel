# PackTug Control Panel — fused operator site

Single site to control the whole PackTug system: **orders / packing /
missions** (mock business layer), the **Niryo Ned1 arm + vision** plane, and
the **WHEELTEC S2000 AGV** (teleop, LiDAR, SLAM mapping, waypoint routes).
Everything server-side is **one FastAPI app**; the old Django plane is gone
for good (v3.8+). Merged history: `packtug-control-panel` + `wheeltec-webctl`
v3.6.6 (`docs/MERGE/`).

## Layout — exactly two running trees

```
backend/     THE SERVER (one uvicorn process, one port)
  webctl/asgi.py      raw-ASGI entrypoint + ws routing + hub lifespan
  webctl/config.py    env registry (WEBCTL_ROBOTS, clamps) — pure Python
  robot/              robot plane: api/hub/ws/navstore/validators
  arm/arm_server.py   arm/vision bridge (FastAPI, mounted in-process)
  arm/*.json          arm_poses.json · arm_sequences.json (saved user data)
  run_server.sh       launcher (flock = single owner)

robot/       THE ROBOT (ships as a unit; default runs from tmpfs)
  start.sh            ONE command = every robot function, nothing installed
  stop.sh             stop / --purge
  start-all.sh        legacy boot-persistent bring-up (crontab @reboot)
  client.py           stdlib-only hub uplink: telemetry+scan+cam+cmd+navd
  navd.py navctl.sh nav_params/ ekf_navctl.yaml   autonomy (opt-in)
  webctl_scan_filter.py webctl_tf_repeater.py     scan mask + TF bridge
  camera_stream.py    D455 RGB bridge :8080 (+ systemd unit & installers)
  watchdog_lidar.sh watchdog_vpn.sh wifi_join.sh  resilience
  robotctl.env.example requirements.txt (zero-dep signpost)
```

Everything else: `src/` + `index.html` = panel SPA (React+TS, builds to
`dist/` + the AGV drive console inlined as a page (`src/pages/agv/`, route
`/drive` — the standalone `agv-console/` SPA merged into the panel), `docs/` guides + API +
legacy/MERGE archives, `tools/` deploy + test harnesses (server-host side).
HTTPS front: see `docs/ACCESS.md` (Caddy lives outside this repo).

## Architecture (one server, one port, one websocket to the robot)

```
 browser ─────────────── http://<hub>:8090 ────────────────────────┐
   │ /            panel SPA (React+TS) incl. AGV console (/drive) │
   │ /api/robot*  /ws/cam (browser viewer)                         │
   │ /api/arm* /api/camera* /api/vision* /api/vehicle* /api/health │
   ▼                                                               │
 ONE uvicorn process :8090  (flock = single owner, all FastAPI)    │
   ├─ robot plane (backend/robot) — hub mailbox, estop, clamps,    │
   │   maps, scan ingest, panel SPA static serving                 │
   └─ arm bridge (backend/arm/arm_server.py create_app, mounted    │
      in-process for its /api/* prefixes — mock or real Ned1)      │
        ▲                                                          │
        │ ONE websocket  /ws/robotctl/<id>?token=  per robot       │
        ▼ (outbound from robot; HTTP long-poll fallback)
 robot/client.py  — single python script on the Jetson:
   telemetry + LiDAR /scan + camera JPEG + cmd consume + navd
   (map/nav/route) all ride that ONE websocket. Zero deps, nothing
   else installed, robot exposes no ports.
```

Safety model unchanged (see `docs/API.md`): server clamps, staleness
zeroing, latched estop, onboard client watchdog. Access control = network
trust (LAN/VPN only, never internet-exposed) + per-robot token.

## Run the server

Requires Python 3.10+ (3.11 and 3.14 tested) and Node 18+.

```bash
python3 -m venv .venv && .venv/bin/pip install -r backend/requirements.txt
npm ci && npm run build                     # panel SPA -> dist/ (incl. AGV console)
cp .env.example .env.server && chmod 600 .env.server   # WEBCTL_ROBOTS=id:token
bash backend/run_server.sh 0.0.0.0 8090
```

`backend/webctl/config.py` loads `.env.server` itself. The tracked `.env` is
the Vite build config and must **not** carry tokens (CS-I4); put only
`VITE_API_BASE` / `VITE_MOCK` there if you need them.

Containerized server: `docker compose up -d --build` — runbook `docker.md`.
The robot side is never containerized (it needs native ROS).

## Run the robot

The default path is ephemeral: `tools/start_robot.sh` (or `robot/start.sh` on
the robot) copies `robot/` into the robot's tmpfs and runs it there. It installs
nothing, so a reboot leaves no code, unit, cron line or NetworkManager profile.

From the laptop (robot reachable over SSH; default target is
`wheeltec@100.73.98.69`, pass `wheeltec@<robot-ip>` to override):

```bash
bash tools/start_robot.sh start wheeltec@<robot-ip> [--env-file LOCAL] [--nav]
bash tools/start_robot.sh status|logs|stop|check wheeltec@<robot-ip>
```

On the robot (repo copied there, e.g. `scp -r robot/ ...`):

```bash
bash robot/start.sh [--arm-link eth0] [--watchdogs] [--nav] [--maps DIR]
bash robot/start.sh status|logs|check
bash robot/stop.sh --purge
```

`--nav` starts SLAM mapping after the client is connected, so the Autonomy
panel is ready (mode `mapping`, pose live) immediately. Without it, navd is
enabled but idle until you press **🗺 Map**; either way **📍 Save point** now
waits for map TF instead of failing with "no pose yet", and auto-starts mapping
if the nav plane is idle.

`check` is a read-only audit: it prints PASS only when no repo code, systemd
unit, crontab line, autostart entry, live process or `arm-link` profile would
survive a reboot. Only `--maps DIR` (saved maps) and the env/token file are
user data that may persist; `teardown.sh` moves maps to
`~/.local/share/packtug/maps` and keeps the token in
`~/.config/wheeltec-robotctl.env`. The legacy persistent layout
(`python3 tools/deploy_robot.py` + `start-all.sh` + crontab `@reboot` +
`setup_*.sh`) still works; remove it with `bash robot/teardown.sh`.

Root-owned extras — D455 camera service, LiDAR/VPN watchdogs, arm-link, WiFi
STA mode — have one-time installers (`setup_camera_service.sh`,
`setup_arm_link.sh`, …). Do not use them on the ephemeral path.

> **Jetson clock:** this Orin's RTC has no battery. After a cold boot the clock
> can start years in the past, Tailscale rejects its certificates, and the
> client logs `No route to host` even though `start.sh` is up. `start.sh`
> prints a warning when it sees this. Fix it with
> `sudo sntp -sS pool.ntp.org && sudo systemctl restart tailscaled`; the robot
> used here also carries a one-shot `packtug-clock.service` that does exactly
> that at boot (a system workaround, not part of `start.sh` / this repo).

## Guides

* `SETUP.md`, `ROBOT_SETUP.md` — deployment walkthroughs.
* `docs/API.md` — every endpoint + wire frames. `docs/NAV.md` — autonomy.
* `AGENTS.md` — arm/vision operational notes (arm traffic, UGREEN link).
* `robot/README.md` — what each robot file does.
* `docs/MERGE/2026-11-21-MERGE-COMPLETION-STD.md` — what "done" means.

## Verification gates

| gate | command |
| --- | --- |
| ROS shim suite | `.venv/bin/python -u tools/test_ros_shims.py` |
| hub integration (76+ checks) | `.venv/bin/python -u tools/integration_test.py` |
| prod launcher smoke | `bash tools/prod_smoke_test.sh` |
| bridge tests | `.venv/bin/python -m pytest tests -q` |
| frontend logic tests | `node --test tests/*.test.mjs` |
| navctl param render sim | `bash tools/sim_navctl_render.sh` |
| ephemeral start-path audit | `python3 tools/check_ephemeral.py` |
| ephemeral run harness | `python3 tests/test_ephemeral_run.py` |
| panel + drive console build | `npm run build` at repo root |
