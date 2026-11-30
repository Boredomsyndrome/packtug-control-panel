#!/usr/bin/env bash
# Run the robot client with ZERO install steps on the robot:
#   * pure-stdlib python3 client (no pip, no apt, internet never required)
#   * env from ~/.config/wheeltec-robotctl.env (or first CLI arg)
#   * runs in your shell / tmux / desktop autostart / (optionally) systemd
#
# Deliberately NO `set -eu` here: ROS/colcon setup.bash scripts reference
# possibly-unbound vars ($COLCON_PREFIX_PATH) and may return nonzero. Under
# `set -u`/`set -e`, SOURCING them kills this shell before python ever
# starts — the exact silent-death bug this launcher used to have (the
# "unbound variable" error even went to /dev/null). A launcher that
# disappears without a message is worse than no launcher.
DIR="$(cd "$(dirname "$0")/.." && pwd)"

# ---- env file ----
ENV_FILE="${1:-${WEBCTL_ENV_FILE:-$HOME/.config/wheeltec-robotctl.env}}"
if [ -f "$ENV_FILE" ]; then
  echo "robotctl: using $ENV_FILE"
  set -a
  # tr -d '\r': env files edited on Windows / copied via USB carry CRLF,
  # which silently poisons values like "http://...:8000\r".
  # eval instead of `. <(tr ...)`: process substitution yields NOTHING on
  # bash 3.2 (macOS) and some hardened shells — the env looked fine, the
  # client started, and it died on "WEBCTL_ROBOT_ID is required". A silent
  # empty environment is exactly the failure mode this launcher exists to avoid.
  eval "$(tr -d '\r' <"$ENV_FILE")" || echo "robotctl: WARNING: env file failed to parse" >&2
  set +a
  if [ -z "${WEBCTL_ROBOT_ID:-}" ] && grep -q '^[[:space:]]*WEBCTL_ROBOT_ID=' "$ENV_FILE"; then
    echo "robotctl: FATAL: $ENV_FILE defines WEBCTL_ROBOT_ID but it did not" >&2
    echo "           reach the environment — check the line for quotes/CRLF." >&2
    exit 1
  fi
else
  echo "robotctl: no env file at $ENV_FILE — copy robot/robotctl.env.example"
  echo "          there (chmod 600) and fill in SERVER/ID/TOKEN. Trying anyway."
fi

# ---- ROS environment: rclpy/cv2 come from here (nothing is installed) ----
[ -f "$DIR/backend/requirements.txt" ] && \
  echo "robotctl: (note: backend/requirements.txt is for the SERVER host, not the robot)"
for f in /opt/ros/humble/setup.bash "$HOME/wheeltec_robot/install/setup.bash"; do
  if [ -f "$f" ]; then
    # shellcheck disable=SC1090
    . "$f"
    rc=$?
    [ $rc -eq 0 ] || echo "robotctl: note: sourcing $f returned rc=$rc (continuing; base ROS may still be OK)" >&2
  fi
done
command -v ros2 >/dev/null 2>&1 || \
  echo "robotctl: note: ros2 CLI not found — if the client logs 'rclpy missing', check $HOME/wheeltec_robot/install/setup.bash exists and source the right ROS setup" >&2

# ---- exec the client (this line printing = wrapper survived) ----
PYBIN="$(command -v python3)"
if [ -z "$PYBIN" ]; then
  echo "robotctl: FATAL: no python3 on PATH (impossible on stock Jetson image — check PATH)" >&2
  exit 1
fi
echo "robotctl: exec $PYBIN -u $DIR/robot/client.py"
exec "$PYBIN" -u "$DIR/robot/client.py"
