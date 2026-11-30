# robot/ — everything the S2000 Jetson runs

This whole folder is the robot deployment. Two ways to put it on the robot:

* `bash tools/start_robot.sh start` — copies it into tmpfs over SSH and runs
  it there. Nothing touches the robot's disk; a reboot leaves no trace.
* `python3 tools/deploy_robot.py …` — the old way: a persistent copy at
  `~/robotctl/` (its live `robotctl.env`, `maps/` and lock files are never
  overwritten), reboot-resident, removable with `robot/teardown.sh`.

Nothing here is containerized: the client is stdlib-only, rclpy/cv2 come from
the stock ROS 2 Humble image.

**One command, zero trace:**

```bash
bash ~/.../robot/start.sh          # start everything available
bash ~/.../robot/start.sh --nav    # + SLAM mapping, autonomy ready
bash ~/.../robot/start.sh status   # what is up (+ camera frame age)
bash ~/.../robot/stop.sh --purge   # stop; delete the tmpfs run dir too
bash ~/.../robot/start.sh check    # PASS/FAIL: does a reboot leave anything?
```

`start.sh` runs the code out of a tmpfs run dir (`/run/user/<uid>/packtug`) and
installs **nothing**: no systemd unit, no crontab `@reboot`, no autostart entry,
no NetworkManager profile. ROS logs, navctl logs, maps, pidfiles and the copied
code all live in that run dir, so after a reboot the robot holds nothing from
this repo. Each unit's generated `ros.sh` exports `ROS_LOCALHOST_ONLY=1`: the
robot's whole ROS graph (base, LiDAR, scan filter, EKF, SLAM, Nav2, client) is
local, and this avoids the wlan0/Tailscale FastDDS partitions that can hide a
vendor node from Nav2. `--arm-link <iface>` gives the arm link for one boot
(`ip` + `ethtool`, no profile); `--env-file` on `tools/start_robot.sh` keeps
even the token off the disk. `--maps DIR` is the only opt-in persistence. `--nav` starts SLAM after the client so the Autonomy page is ready; without it the Map button starts SLAM, and Save point waits for map TF instead of erroring.

The older boot-persistent layout still ships (`start-all.sh` + crontab,
`setup_camera_service.sh`, `setup_camera_watchdog.sh`, `setup_arm_link.sh`,
`wheeltec-robotctl.service`). It survives reboots by design; `teardown.sh`
removes it, and `start.sh check` tells you whether any of it is on the machine.

| file | function |
| --- | --- |
| `start.sh` | **the entrypoint**: ephemeral start/stop/status/logs/check for base + LiDAR + ASTRA + camera + client(+navd), optional in-process watchdogs, `--nav` starts SLAM mapping |
| `stop.sh` | shorthand for `start.sh stop` |
| `start-all.sh` | legacy bring-up for the cron/`@reboot` layout (kept for machines already installed that way) |
| `client.py` | the ONE websocket uplink: telemetry, /scan, camera JPEG, cmd consume, nav mailbox. Run directly or via `run_client.sh` (sources ROS + env, used by `wheeltec-robotctl.service`) |
| `navd.py`, `navctl.sh`, `nav_params/`, `ekf_navctl.yaml` | autonomy plane: slam_toolbox mapping, Nav2 localize/route (docs/NAV.md) |
| `webctl_scan_filter.py`, `webctl_tf_repeater.py` | rear-mask widening on /scan→/scan_filtered; odom TF bridge for the cage |
| `camera_stream.py` | D455 RGB MJPEG bridge :8080 — started by `start.sh` (ephemeral); the systemd unit is the legacy boot-persistent alternative |
| `setup_arm_link.sh` | NetworkManager `arm-link` profile (UGREEN → Ned1, 100 Mb/s FD) |
| `watchdog_lidar.sh`, `watchdog_vpn.sh` | LiDAR / hub-link supervision: run in-process by `start.sh --watchdogs`, or from crontab in the legacy layout |
| `wifi_join.sh` | factory AP → WiFi STA mode once |
| `teardown.sh` | **audit / remove every trace of this folder from the robot** (`--check` is read-only); it moves maps to `~/.local/share/packtug/maps` and the token to `~/.config/wheeltec-robotctl.env`, then deletes `~/robotctl` — see `ROBOT_SETUP.md` §10 |
| `robotctl.env.example` | copy to `~/.config/wheeltec-robotctl.env` (chmod 600) — SERVER list, ID, TOKEN, `WEBCTL_NAV=1` |
| `requirements.txt` | signpost: ZERO dependencies by design |

Paths on the robot (`~/robotctl/...`) and the `/robotctl/<id>/...` hub API
URLs are wire contracts — they keep the old name even though the repo folder
is now `robot/`.

## What survives a reboot

With `start.sh`: **nothing**. Everything it writes goes to the tmpfs run dir —
code copy, `bin/*.sh` launchers, `logs/`, `pids/`, `ros/log/`, `maps/` — and
its `check` verb audits the machine and prints PASS/FAIL accordingly. Only
`--maps DIR` (and an env file outside the run dir) persists, and both say so
when used.

The legacy layout does persist, and if a robot was ever installed that way the
remnants are still there: `packtug-camera.service` (+ watchdog timer and
`~/camera_stream.py`), crontab `@reboot … start-all.sh` plus the two watchdog
cron lines, the NetworkManager `arm-link` profile, optionally
`wheeltec-robotctl.service` + `/etc/wheeltec-robotctl.env`, an autostart
`.desktop`, `~/robotctl/` (code, `robotctl.env`, `maps/`), `~/robotctl.bak-*`
deploy backups and `/tmp/*.log`. `bash robot/start.sh check` lists them;
`bash robot/teardown.sh` removes the code and moves user data out
(`~/.local/share/packtug/maps`, `~/.config/wheeltec-robotctl.env`) so that a
re-check prints PASS; `--wipe-data` drops the data too.
