#!/usr/bin/env bash
# Install the D455 MJPEG bridge as a boot service.
#
#   sudo robot/setup_camera_service.sh          # install + enable at boot
#   sudo robot/setup_camera_service.sh --remove # full uninstall (or: bash robot/teardown.sh)
#
# The unit's ExecStart runs $HOME/camera_stream.py, so that file must exist —
# installing only the unit used to leave an enabled service that failed every
# 5 s forever, at every boot. This script now installs the bridge too.
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"

if [ "${1:-}" = "--remove" ]; then
  sudo systemctl disable --now packtug-camera.service 2>/dev/null || true
  sudo rm -f /etc/systemd/system/packtug-camera.service
  sudo systemctl daemon-reload
  echo "removed packtug-camera.service (~/camera_stream.py left in place; rm it yourself or run robot/teardown.sh)"
  exit 0
fi

RUN_USER="${SUDO_USER:-wheeltec}"
RUN_HOME="$(getent passwd "$RUN_USER" 2>/dev/null | cut -d: -f6 || true)"
[ -n "$RUN_HOME" ] || RUN_HOME="$(python3 -c \
  'import pwd,sys; print(pwd.getpwnam(sys.argv[1]).pw_dir)' "$RUN_USER" 2>/dev/null || true)"
[ -n "$RUN_HOME" ] || RUN_HOME="/home/$RUN_USER"
[ -d "$RUN_HOME" ] || { echo "no home dir for user '$RUN_USER' ($RUN_HOME) — run this on the robot"; exit 1; }
RUN_GROUP="$(id -gn "$RUN_USER" 2>/dev/null || echo "$RUN_USER")"
BRIDGE="$RUN_HOME/camera_stream.py"

if [ ! -f "$BRIDGE" ]; then
  sudo install -m 644 -o "$RUN_USER" -g "$RUN_GROUP" "$DIR/camera_stream.py" "$BRIDGE"
  echo "installed $BRIDGE (ExecStart target)"
elif ! cmp -s "$DIR/camera_stream.py" "$BRIDGE"; then
  echo "NOTE: $BRIDGE differs from the repo copy — keeping the robot's version."
  echo "      To sync it:  sudo install -m 644 -o $RUN_USER -g $RUN_GROUP \\"
  echo "                       $DIR/camera_stream.py $BRIDGE"
fi

sudo install -m 644 "$DIR/packtug-camera.service" /etc/systemd/system/packtug-camera.service
sudo systemctl daemon-reload
sudo systemctl enable --now packtug-camera.service
echo "enabled packtug-camera.service — starts at boot; remove with 'sudo $0 --remove'"
