# LAN access — server and robot

This project supports one topology: the **Docker server and the robots on the
same LAN / Wi-Fi**. Everything runs locally; no internet-facing proxy or
certificate is required.

The container publishes `0.0.0.0:8090`; the browser uses
`http://<server-lan-ip>:8090/` and each robot uses
`WEBCTL_SERVER=http://<server-lan-ip>:8090`.

## 1. Server (Docker)

Install Docker Engine + Compose v2 (Docker Desktop, or
`curl -fsSL https://get.docker.com | sh` on Linux), then from the repo:

```bash
cp .env.example .env.server && chmod 600 .env.server
# edit WEBCTL_ROBOTS="<robot-id>:<token>"
docker compose up -d --build
docker compose ps
```

Find the server's LAN address and confirm the port is reachable:

```bash
ip -4 addr show | grep 'inet '
# or: hostname -I
curl -s http://127.0.0.1:8090/api/health
```

If a host firewall is enabled, allow TCP 8090 from the LAN, e.g.
`sudo ufw allow 8090/tcp`. Do not expose 8090 to the public internet.

## 2. Robot

Put the robot on the same LAN/Wi-Fi. Copy the `robot/` folder to the robot
(or use `tools/start_robot.sh` from a workstation), then set the server URL:

```ini
# ~/.config/wheeltec-robotctl.env  (chmod 600)
WEBCTL_SERVER=http://<server-lan-ip>:8090
WEBCTL_ROBOT_ID=<robot-id>
WEBCTL_ROBOT_TOKEN=<token>
WEBCTL_NAV=1
```

Test reachability from the robot:

```bash
curl -s http://<server-lan-ip>:8090/api/health
```

Start the robot stack from the repo copy on the robot:

```bash
bash robot/start.sh --nav
# or from a workstation: bash tools/start_robot.sh start wheeltec@<robot-ip> --nav
```

The client should log `websocket up -> ws://<server-lan-ip>:8090/...` and the
panel's fleet chip should turn green.

## 3. Browser

Open `http://<server-lan-ip>:8090/` on a machine on the same LAN. Access
control is network trust plus the per-robot token; never expose the port to the
internet.

## 4. Troubleshooting

| symptom | check |
| --- | --- |
| `curl` cannot connect | server and client on the same subnet? Docker container running (`docker compose ps`)? host firewall allows 8090? |
| browser shows robot OFFLINE | robot's `WEBCTL_SERVER` uses the **server LAN IP**, not `127.0.0.1`; robot token matches `WEBCTL_ROBOTS`; client log shows the ws URL |
| server IP changed | give the server host a DHCP reservation, or update `WEBCTL_SERVER` on the robot |
| camera blank | `CAMERA_STREAM_URL`/`CAMERA_*` point at the robot's LAN IP port 8080 (see `docker.md`) |
