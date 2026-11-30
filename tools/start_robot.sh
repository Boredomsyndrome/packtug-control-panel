#!/usr/bin/env bash
# start_robot.sh — ONE command from the laptop: put the robot stack on the
# robot's tmpfs and run it there. Nothing is written to the robot's disk, so
# a reboot leaves no trace (verify with the `check` verb, or reboot and run it).
#
#   bash tools/start_robot.sh start  [ssh-target] [extra start.sh flags]
#   bash tools/start_robot.sh status [ssh-target]
#   bash tools/start_robot.sh logs   [ssh-target] [base|lidar|astra|camera|client]
#   bash tools/start_robot.sh stop   [ssh-target] [--purge]
#   bash tools/start_robot.sh check  [ssh-target]     ← PASS/FAIL: reboot-clean?
#
#   ssh-target default: $PACKTUG_ROBOT or wheeltec@100.73.98.69
#
# Extras understood here:
#   --env-file LOCAL   upload a robotctl env (token) into tmpfs and use it, so
#                      the token never lands on the robot's disk
#   --arm-link IFACE   one-boot UGREEN→arm link (needs sudo on the robot)
#   --watchdogs        in-process LiDAR/hub supervision instead of cron
#
# Everything runs under /run/user/<uid>/packtug on the robot (tmpfs): code,
# logs, pidfiles, ROS logs. No systemd unit, no crontab, no autostart, no
# NetworkManager profile — the reboot cleans it all.
set -uo pipefail

REPO="$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)"
TARGET="${PACKTUG_ROBOT:-wheeltec@100.73.98.69}"
ENV_LOCAL=""
CMD=""
FORWARD=()
SSH_OPTS="${SSH_OPTS:-}"

for a in "$@"; do
  case "$a" in
    start|status|stop|logs|check|restart) CMD="$a" ;;
    --env-file) NEED_ENV=1 ;;
    *)
      if [ "${NEED_ENV:-0}" = 1 ]; then ENV_LOCAL="$a"; NEED_ENV=0; continue; fi
      case "$a" in
        *@*|*.*|localhost) TARGET="$a" ;;
        *) FORWARD+=("$a") ;;
      esac ;;
  esac
done
[ -n "$CMD" ] || CMD=start
if [ "${1:-}" = "" ] || [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
  sed -n '2,26p' "$0"; [ -n "${1:-}" ] && exit 0; CMD=start
fi

ssh_t() { # shellcheck disable=SC2086
  ssh $SSH_OPTS "$TARGET" "$@"
}

echo "robot: $TARGET"

# tmpfs run dir, resolved with the robot's own uid
RUN="$(ssh_t 'echo "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/packtug"')" || {
  echo "cannot reach $TARGET over ssh" >&2; exit 1; }
echo "run dir (tmpfs on the robot): $RUN"

push() {
  local tar_c="tar czf - robot"
  echo "uploading $REPO/robot → $RUN/robot (memory only)"
  # shellcheck disable=SC2086
  ssh $SSH_OPTS "$TARGET" "mkdir -p '$RUN' && rm -rf '$RUN/robot'" || exit 1
  (cd "$REPO" && tar czf - robot) |
    ssh $SSH_OPTS "$TARGET" "tar xzf - -C '$RUN'" || exit 1
  [ -n "$ENV_LOCAL" ] && {
    echo "uploading env (token) → $RUN/robotctl.env (memory only, chmod 600)"
    ssh $SSH_OPTS "$TARGET" "umask 077; cat > '$RUN/robotctl.env'" < "$ENV_LOCAL" || exit 1
  }
  return 0
}

case "$CMD" in
  start|restart)
    push
    # shellcheck disable=SC2086
    ssh_t "PACKTUG_RUN='$RUN' bash '$RUN/robot/start.sh' start --in-place \
      ${FORWARD[*]-}"
    ;;
  stop)
    # shellcheck disable=SC2086
    ssh_t "PACKTUG_RUN='$RUN' bash '$RUN/robot/start.sh' stop ${FORWARD[*]-}"
    ;;
  status)
    ssh_t "PACKTUG_RUN='$RUN' bash '$RUN/robot/start.sh' status"
    ;;
  logs)
    ssh_t "PACKTUG_RUN='$RUN' bash '$RUN/robot/start.sh' logs ${FORWARD[*]-}"
    ;;
  check)
    # Read-only audit: ship the checker into tmpfs, run it, delete it again.
    ssh_t "rm -rf '$RUN/_check' && mkdir -p '$RUN/_check'"
    # Ship the teardown too: a FAIL prints `bash <code>/teardown.sh`, and
    # that path must exist in the throwaway _check copy.
    (cd "$REPO" && tar czf - robot/start.sh robot/teardown.sh) |
      ssh $SSH_OPTS "$TARGET" "tar xzf - -C '$RUN/_check'" || exit 1
    ssh_t "bash '$RUN/_check/robot/start.sh' check"; rc=$?
    ssh_t "rm -rf '$RUN/_check'"
    exit $rc
    ;;
esac
