#!/usr/bin/env bash
# start.sh — ONE command brings up every robot function, and a reboot then
# leaves NOTHING behind. Nothing is installed:
#
#   * no systemd unit, no timer            → nothing starts at boot
#   * no crontab line                      → no @reboot, no watchdog cron
#   * no ~/.config/autostart entry
#   * no writes to /etc, no NetworkManager profile
#   * code, launcher scripts, logs, pidfiles and ROS logs all live in a tmpfs
#     run dir (/run/user/<uid>/packtug) → the kernel deletes it at reboot
#
# Usage (on the robot; from the laptop use tools/start_robot.sh):
#
#   bash start.sh                   start everything available
#   bash start.sh status            what is up + camera frame age
#   bash start.sh logs [name] [-f]  tail a log (base|lidar|astra|camera|client|watchdog)
#   bash start.sh stop [--purge]    stop cleanly (--purge also deletes the run dir)
#   bash start.sh check             audit the machine: is it reboot-clean? PASS/FAIL
#
# Options:
#   --env FILE       robotctl env (token). Search order: $PACKTUG_ENV,
#                    <run>/robotctl.env, <code>/robotctl.env,
#                    ~/robotctl/robotctl.env, ~/.config/wheeltec-robotctl.env.
#                    A file outside the run dir survives a reboot — pass
#                    --env <tmpfs path> for a truly zero-trace run.
#   --arm-link IFACE set up the UGREEN→arm link for THIS BOOT ONLY (sudo ip +
#                    ethtool 100M FD). Unlike setup_arm_link.sh it creates no
#                    NetworkManager profile, so it disappears on reboot.
#   --no-base --no-lidar --no-astra --no-camera --no-client   skip a function
#   --watchdogs      supervise LiDAR + hub link in-process (replaces the cron
#                    watchdog_lidar.sh / watchdog_vpn.sh); dies with stop
#   --nav            start SLAM mapping after base+LiDAR (autonomy ready);
#                    without it, navd is enabled but idle until 🗺 Map in the UI
#   --in-place       run the code where it is (default: copy it into tmpfs)
#   --maps DIR       write saved maps to DIR (persists! opt-in user data)
#   PACKTUG_RUN=path override the run dir        PACKTUG_MAPS=dir same as --maps
set -o pipefail

CODE="$(cd "$(dirname "$0")" 2>/dev/null && pwd)"
RUN="${PACKTUG_RUN:-}"
RUN_WARN=""
ENVF="${PACKTUG_ENV:-}"
ARM_IFACE=""
IN_PLACE=0 PURGE=0 MAPS="${PACKTUG_MAPS:-}"
SKIP_BASE=0 SKIP_LIDAR=0 SKIP_ASTRA=0 SKIP_CAMERA=0 SKIP_CLIENT=0
WITH_WATCHDOGS=0
START_NAV=0
CMD=start LOGWanted="" LOGFollow=0
NEED=""

for a in "$@"; do
  case "$a" in
    start|stop|status|check|logs) CMD="$a" ;;
    --env)      NEED=env ;;
    --arm-link) NEED=arm ;;
    --maps)     NEED=maps ;;
    --in-place) IN_PLACE=1 ;;
    --purge)    PURGE=1 ;;
    --watchdogs) WITH_WATCHDOGS=1 ;;
    --nav)       START_NAV=1 ;;
    --no-base)   SKIP_BASE=1 ;;
    --no-lidar)  SKIP_LIDAR=1 ;;
    --no-astra)  SKIP_ASTRA=1 ;;
    --no-camera) SKIP_CAMERA=1 ;;
    --no-client) SKIP_CLIENT=1 ;;
    -f|--follow) LOGFollow=1 ;;
    -h|--help)   sed -n '2,38p' "$0"; exit 0 ;;
    *)
      case "$NEED" in
        env)  ENVF="$a"; NEED=""; continue ;;
        arm)  ARM_IFACE="$a"; NEED=""; continue ;;
        maps) MAPS="$a"; NEED=""; continue ;;
      esac
      case "$a" in
        base|lidar|astra|camera|client|watchdog) LOGWanted="$a" ;;
        *) echo "start.sh: unknown argument '$a' (--help)" >&2; exit 2 ;;
      esac ;;
  esac
done

UNITS="base lidar astra camera client watchdog"

# ------------------------------------------------------------- run dir
resolve_run() {
  [ -n "$RUN" ] || {
    if [ -n "${XDG_RUNTIME_DIR:-}" ] && [ -d "$XDG_RUNTIME_DIR" ] && [ -w "$XDG_RUNTIME_DIR" ]; then
      RUN="$XDG_RUNTIME_DIR/packtug"
    elif sudo -n true 2>/dev/null && [ -d /run ]; then
      sudo -n install -d -o "$(id -u)" -g "$(id -gn)" /run/packtug 2>/dev/null && RUN=/run/packtug
    else
      RUN="/tmp/packtug.$(id -u)"
      RUN_WARN="$RUN is not on tmpfs: a reboot can leave files here. Run 'start.sh stop --purge' before powering off, or set PACKTUG_RUN under /run/user/<uid>."
    fi
  }
  mkdir -p "$RUN" || { echo "start.sh: cannot create run dir $RUN" >&2; exit 1; }
  local fs
  fs="$(df -PT "$RUN" 2>/dev/null | awk 'NR==2{print $2}')"   # tmpfs on Linux
  case "$fs" in
    tmpfs) : ;;
    "") [ -n "$RUN_WARN" ] || RUN_WARN="cannot confirm that $RUN is tmpfs" ;;
    *)  RUN_WARN="$RUN lives on filesystem '$fs', not tmpfs — files there survive a reboot (use --purge)" ;;
  esac
}

pidfile() { echo "$RUN/pids/$1.pid"; }
logfile() { echo "$RUN/logs/$1.log"; }

# This Jetson's RTC has no battery; a cold boot can start years in the past.
# Tailscale rejects its certificates until the clock is sane (the client then
# logs "No route to host" and the hub stays OFFLINE). Warn loudly; fixing it
# needs root, so point at the one-liner instead of failing the start.
clock_warn() {
  local y; y="$(date +%Y 2>/dev/null || echo 0)"
  if [ "${y:-0}" -lt 2025 ]; then
    echo "  WARNING: system clock is $(date 2>/dev/null || echo unknown) — Tailscale/hub will fail."
    echo "           Fix: sudo sntp -sS pool.ntp.org; then sudo systemctl try-restart tailscaled"
  fi
}

alive() {
  local f; f="$(pidfile "$1")"
  [ -f "$f" ] || return 1
  local p; p="$(cat "$f" 2>/dev/null)"
  [ -n "$p" ] && kill -0 "$p" 2>/dev/null
}

# --------------------------------------------------- per-unit launcher scripts
write_rosrc() {
  cat > "$RUN/bin/ros.sh" <<'EOF'
# Pin this run's ROS graph to loopback. On this Jetson the default FastDDS
# graph sometimes partitions across wlan0/tailscale0 (a vendor base node can
# be invisible while the LiDAR is not), and a late /map or costmap subscriber
# never gets the transient-local latch. Everything the robot stack needs is
# on the same machine; localhost-only makes /scan, /odom, TF and Nav2
# deterministic. External RViz is not part of this deployment.
export ROS_LOCALHOST_ONLY=1
source /opt/ros/humble/setup.bash 2>/dev/null
for ws in "$HOME/wheeltec_ros2/install/setup.bash" "$HOME/wheeltec_robot/install/setup.bash"; do
  [ -f "$ws" ] && source "$ws" 2>/dev/null
done
EOF
}

write_launcher() { # name  body(lines)
  mkdir -p "$RUN/bin"
  {
    echo "#!/usr/bin/env bash"
    echo "# generated by start.sh — ephemeral, lives in tmpfs"
    echo "export ROS_HOME=\"$RUN/ros\" ROS_LOG_DIR=\"$RUN/ros/log\""
    # Everything our code writes is redirected into the tmpfs run dir:
    #   PACKTUG_LOG_DIR  navctl/watchdog/realsense logs   (default /tmp)
    #   WEBCTL_NAV_DIR   navd home + navctl.sh            (default ~/robotctl)
    #   WEBCTL_MAPS_DIR  saved maps                       (default ~/robotctl/maps)
    #   WEBCTL_ENV_FILE  the env/token the watchdogs read  (default ~/robotctl/robotctl.env)
    echo "export PACKTUG_LOG_DIR=\"$RUN/logs\" WEBCTL_NAV_DIR=\"$SRC\" WEBCTL_MAPS_DIR=\"$MAPS_DIR\" WEBCTL_ENV_FILE=\"${ENVF:-}\""
    echo "mkdir -p \"\$ROS_LOG_DIR\""
    echo "[ -f \"$RUN/bin/ros.sh\" ] && source \"$RUN/bin/ros.sh\" 2>/dev/null"
    printf '%s\n' "$2"
  } > "$RUN/bin/$1.sh"
  chmod +x "$RUN/bin/$1.sh"
}

spawn() { # name [body]  — with a body, generate the launcher first; detached, own session, pid recorded
  local name="$1"; shift
  [ $# -gt 0 ] && write_launcher "$name" "$*"
  [ -f "$RUN/bin/$name.sh" ] || { echo "  $name      no launcher script, skipped"; return 1; }
  setsid bash "$RUN/bin/$name.sh" </dev/null >"$(logfile "$name")" 2>&1 &
  local pid=$!
  echo "$pid" > "$(pidfile "$name")"
  printf '  %-9s pid %-7s log %s\n' "$name" "$pid" "$(logfile "$name")"
}

# camera_stream.py launches realsense2_camera with start_new_session=True;
# killing only the `ros2 launch` PID leaves the node holding /dev/video0 (its
# argv has no camera_name string). Kill the launch's process group, then any
# orphan node that outlived it.
kill_d455() {
  local p pg
  for p in $(pgrep -f "[r]os2 launch realsense2_camera.*camera_name:=d455" 2>/dev/null); do
    pg="$(ps -o pgid= -p "$p" 2>/dev/null | tr -d ' ')"
    [ -n "$pg" ] && kill -TERM -- "-$pg" 2>/dev/null
  done
  sleep 1
  pkill -f "[r]ealsense2_camera_node" 2>/dev/null
  return 0
}

kill_unit() { # name → SIGTERM the whole session, escalate after ~10 s
  alive "$1" || { rm -f "$(pidfile "$1")"; return 0; }
  local p; p="$(cat "$(pidfile "$1")")"
  # Each unit is its own session (setsid), so killing the group takes the
  # ros2 launch children with it — no pkill -f guesswork, and the vendor
  # nodes someone else started are never touched.
  kill -TERM -- "-$p" 2>/dev/null || kill -TERM "$p" 2>/dev/null
  local i
  for i in $(seq 1 20); do kill -0 "$p" 2>/dev/null || break; sleep 0.5; done
  kill -0 "$p" 2>/dev/null && { kill -KILL -- "-$p" 2>/dev/null || kill -KILL "$p" 2>/dev/null; }
  rm -f "$(pidfile "$1")"
  printf '  %-9s stopped\n' "$1"
}

enabled() {
  case "$1" in
    base)   [ "$SKIP_BASE" = 0 ] ;;
    lidar)  [ "$SKIP_LIDAR" = 0 ] ;;
    astra)  [ "$SKIP_ASTRA" = 0 ] ;;
    camera) [ "$SKIP_CAMERA" = 0 ] ;;
    client) [ "$SKIP_CLIENT" = 0 ] ;;
    watchdog) [ "$WITH_WATCHDOGS" = 1 ] ;;
    *) return 1 ;;
  esac
}

# ------------------------------------------------------------------ start
do_start() {
  resolve_run
  mkdir -p "$RUN/pids" "$RUN/logs" "$RUN/bin" "$RUN/ros/log"
  echo "== packtug robot start — run dir $RUN =="
  clock_warn

  # Code: copy into tmpfs so nothing under $HOME is needed while running.
  SRC="$CODE"
  if [ "$IN_PLACE" = 0 ] && [ "$CODE" != "$RUN/robot" ]; then
    rm -rf "$RUN/robot.new"
    if cp -a "$CODE" "$RUN/robot.new" 2>/dev/null; then
      rm -rf "$RUN/robot" && mv "$RUN/robot.new" "$RUN/robot" && SRC="$RUN/robot"
    else
      rm -rf "$RUN/robot.new"
      echo "  (copy to tmpfs failed — running from $CODE instead)"
    fi
  elif [ "$CODE" = "$RUN/robot" ]; then
    SRC="$RUN/robot"
  fi
  MAPS_DIR="${MAPS:-$SRC/maps}"
  echo "  code:  $SRC"
  echo "  maps:  $MAPS_DIR$( [ -n "$MAPS" ] && echo '  ← PERSISTENT (survives a reboot)' )"

  if [ -z "$ENVF" ]; then
    for c in "$RUN/robotctl.env" "$SRC/robotctl.env" \
             "$HOME/robotctl/robotctl.env" "$HOME/.config/wheeltec-robotctl.env"; do
      [ -f "$c" ] && { ENVF="$c"; break; }
    done
  fi
  case "$ENVF" in
    "")      echo "  env:   NONE — client.py will exit (needs WEBCTL_ROBOT_ID/TOKEN/SERVER)" ;;
    "$RUN"/*) echo "  env:   $ENVF (tmpfs — gone at reboot)" ;;
    *)       echo "  env:   $ENVF  ← outside the run dir, so THIS file survives a reboot" ;;
  esac
  write_rosrc

  # Match only our runtime scripts. A bare "$RUN/robot/" also matches the
  # SSH shell that invoked this start/stop (its command line contains that
  # path), causing a false "earlier start" or a self-kill on stop.
  if pgrep -f "$RUN/robot/(client[.]py|navd[.]py|camera_stream[.]py)" >/dev/null 2>&1; then
    echo "  (processes from an earlier start of this run dir are up — stopping them)"
    for u in watchdog client camera astra lidar base; do kill_unit "$u"; done
  fi

  enabled base && { spawn base "exec ros2 launch turn_on_wheeltec_robot base_serial.launch.py"
    sleep 3
    pgrep -f '[w]heeltec_robot_node' >/dev/null 2>&1 ||
      echo "  base:     NOT up — no wheeltec_robot_node; tail $(logfile base)"
  }
  sleep 2

  if enabled lidar; then
    local try
    for try in 1 2; do
      spawn lidar "exec ros2 launch turn_on_wheeltec_robot wheeltec_lidar.launch.py"
      sleep 8
      pgrep -f lslidar_driver_node >/dev/null 2>&1 && break
      [ "$try" = 1 ] && echo "  lidar: first attempt failed (serial port busy?), retrying"
    done
    pgrep -f '[l]slidar_driver_node' >/dev/null 2>&1 ||
      echo "  lidar:    NOT up after 2 attempts — tail $(logfile lidar)"
  fi

  if enabled astra; then
    if [ -f "$HOME/ws_astra/install/setup.bash" ]; then
      if pgrep -f '[a]stra_camera_node' >/dev/null 2>&1; then
        echo "  astra   already running (not ours — left alone)"
      else
        write_launcher astra "source \"\$HOME/ws_astra/install/setup.bash\" 2>/dev/null
exec ros2 launch astra_camera astra.launch.xml"
        spawn astra
      fi
    else
      echo "  astra   skipped (no ~/ws_astra overlay)"
    fi
  fi

  if enabled camera; then
    if lsusb 2>/dev/null | grep -qi '8086:0b5c'; then :; else
      echo "  camera  D455 not enumerated in lsusb (8086:0b5c) — starting anyway, /health will say why there are no frames"
    fi
    # camera_stream.py launches realsense2_camera in its own session; a hard
    # kill of a previous camera unit can orphan it holding /dev/video0. Clear
    # that before spawning a second one (the [r] stops this shell matching).
    if pgrep -f "[r]ealsense2_camera.*camera_name:=d455" >/dev/null 2>&1; then
      echo "  camera  stopping a stale D455 realsense launch first"
      kill_d455
      sleep 2
    fi
    spawn camera "exec python3 '$SRC/camera_stream.py' --manage-camera --mode rgb --port 8080"
  fi

  if enabled client; then
    write_launcher client "exec bash '$SRC/run_client.sh' ${ENVF:+"'$ENVF'"}"
    spawn client
  fi

  if [ "$START_NAV" = 1 ]; then
    if [ -x "$SRC/navctl.sh" ] || [ -f "$SRC/navctl.sh" ]; then
      echo "  nav:   starting SLAM mapping (autonomy ready)"
      ROS_LOCALHOST_ONLY=1 WEBCTL_NAV_DIR="$SRC" WEBCTL_MAPS_DIR="$MAPS_DIR" \
        PACKTUG_LOG_DIR="$RUN/logs" bash "$SRC/navctl.sh" map-on \
        || echo "  nav:   mapping failed — use the 🗺 Map button and check $(logfile nav_map.log)"
    else
      echo "  nav:   skipped (no navctl.sh in $SRC)"
    fi
  fi

  if [ "$WITH_WATCHDOGS" = 1 ]; then
    write_launcher watchdog "while :; do
  bash '$SRC/watchdog_lidar.sh' 2>/dev/null; sleep 120
  bash '$SRC/watchdog_vpn.sh'   2>/dev/null; sleep 120
done"
    spawn watchdog
  fi

  if [ -n "$MAPS" ]; then
    mkdir -p "$MAPS" && rm -rf "$SRC/maps" && ln -s "$MAPS" "$SRC/maps"
    echo "  maps:  symlinked $SRC/maps → $MAPS (this one directory is persistent)"
  fi

  if [ -n "$ARM_IFACE" ]; then
    echo "  arm-link $ARM_IFACE (this boot only — no NetworkManager profile):"
    sudo ip link set "$ARM_IFACE" up 2>&1 | sed 's/^/    /'
    ip -4 addr show dev "$ARM_IFACE" 2>/dev/null | grep -q '169\.254\.200\.1' ||
      sudo ip addr add 169.254.200.1/16 dev "$ARM_IFACE" 2>&1 | sed 's/^/    /'
    sudo ethtool -s "$ARM_IFACE" speed 100 duplex full autoneg off 2>&1 | sed 's/^/    /'
    echo "    check: ip -br addr show $ARM_IFACE ; ping -c2 169.254.200.200"
  fi

  sleep 2; echo
  do_status; echo
  echo "  Persistence audit — what a reboot would resurrect:"
  persistence_audit | sed 's/^/    /'
  echo
  [ -n "$RUN_WARN" ] && echo "  WARNING: $RUN_WARN"
  echo "  All stop:  bash $0 stop --purge"
}

persistence_audit() {
  local hits="" u
  for u in packtug-camera.service packtug-camera-watchdog.service \
           packtug-camera-watchdog.timer wheeltec-robotctl.service; do
    systemctl list-unit-files --no-legend "$u" 2>/dev/null | grep -q "^$u" && hits="$hits $u"
  done
  crontab -l 2>/dev/null | grep -qE 'start-all\.sh|stack_up\.sh|watchdog_lidar\.sh|watchdog_vpn\.sh' \
    && hits="$hits crontab"
  [ -e "$HOME/.config/autostart/wheeltec-robotctl.desktop" ] && hits="$hits autostart"
  [ -e /usr/local/sbin/packtug-camera-watchdog ] && hits="$hits /usr/local/sbin/packtug-camera-watchdog"
  [ -e /etc/wheeltec-robotctl.env ] && hits="$hits /etc/wheeltec-robotctl.env"
  if [ -n "$hits" ]; then
    echo "FOUND remnants from the old install:$hits"
    echo "→ remove them:  bash $CODE/teardown.sh"
  else
    echo "none — no unit, timer, crontab line or autostart entry exists"
  fi
  nmcli -t -f NAME connection show 2>/dev/null | grep -qx arm-link &&
    echo "note: NetworkManager profile 'arm-link' exists (installed earlier, not by start.sh); it persists across reboots"
  return 0
}

# ----------------------------------------------------------------- status
do_status() {
  echo "== status =="
  local u any=0
  for u in $UNITS; do
    if alive "$u"; then any=1; printf '  %-9s UP   pid %s\n' "$u" "$(cat "$(pidfile "$u")")"; fi
  done
  [ "$any" = 0 ] && echo "  nothing running from this run dir"
  if alive camera; then
    local age
    age="$(curl -fsS -m 3 http://127.0.0.1:8080/health 2>/dev/null |
           python3 -c 'import json,sys; print(json.load(sys.stdin)["color"].get("age_sec"))' 2>/dev/null)"
    echo "  camera  /health color.age_sec=${age:-no-answer-yet}"
  fi
  if alive client; then
    tail -2 "$(logfile client)" 2>/dev/null | sed 's/^/  client log: /'
  fi
  return 0
}

do_logs() {
  resolve_run
  local f
  if [ -n "$LOGWanted" ]; then f="$(logfile "$LOGWanted")"; else f="$RUN/logs/"*.log; fi
  if [ "$LOGFollow" = 1 ]; then tail -n 40 -f $f; else tail -n 25 $f 2>/dev/null; fi
}

# ------------------------------------------------------------------- stop
do_stop() {
  resolve_run
  # --purge may delete the folder we are running from → re-exec from /tmp.
  if [ "${_PACKTUG_START:-}" != 1 ]; then
    case "$CODE" in
      "$RUN"/*)
        if cp "$CODE/start.sh" /tmp/.packtug-start.sh 2>/dev/null; then
          export _PACKTUG_START=1 PACKTUG_RUN="$RUN"
          trap 'rm -f /tmp/.packtug-start.sh' EXIT
          exec bash /tmp/.packtug-start.sh stop $([ "$PURGE" = 1 ] && echo --purge)
        fi ;;
    esac
  fi
  cd / 2>/dev/null || true
  echo "== stop =="
  # Supervisor first (it would relaunch things), then the client (its SIGTERM
  # path zeroes /cmd_vel), then sensors, then the base driver.
  local u had_camera=0
  alive camera && had_camera=1
  for u in watchdog client nav camera astra lidar base; do kill_unit "$u"; done
  # Safety net: camera_stream's realsense child is in its own session. The
  # SIGTERM handler normally stops it, but a hard-killed camera unit must not
  # leave the D455 owned by an orphan (next start = "Device or resource busy").
  if [ "$had_camera" = 1 ]; then
    kill_d455
  fi
  # The nav plane is spawned on demand by navd, so it is not pidfiled. Stop it
  # with the SAME redirects a start would have used, so `stop` cannot create
  # ~/robotctl or /tmp/nav_*.log on an ephemeral run.
  SRC="$RUN/robot"; MAPS_DIR="$SRC/maps"
  [ -d "$SRC" ] || SRC="$CODE"
  if [ -n "${src_navctl:-}" ] && [ -x "$src_navctl" ]; then
    WEBCTL_NAV_DIR="$SRC" WEBCTL_MAPS_DIR="$MAPS_DIR" PACKTUG_LOG_DIR="$RUN/logs" \
      bash "$src_navctl" stop >/dev/null 2>&1
  fi
  pkill -f "[w]ebctl_navctl_tf|[w]ebctl_navctl_ekf|[w]ebctl_scan_filter" 2>/dev/null
  # Anything still running our code out of the run dir (navd, stragglers).
  # Do NOT use a bare "$RUN/robot/": that matches the invoking SSH shell and
  # kills the stop connection (observed as "Connection reset by peer").
  pkill -f "$RUN/robot/(client[.]py|navd[.]py|camera_stream[.]py)" 2>/dev/null
  sleep 1
  rm -f "$RUN"/pids/*.pid 2>/dev/null
  do_status
  if [ "$PURGE" = 1 ]; then
    rm -rf "$RUN"
    echo "  run dir deleted ($RUN) — nothing left; a reboot finds an untouched machine"
  else
    echo "  logs kept in $RUN (tmpfs clears them at reboot anyway; --purge deletes now)"
  fi
}

# ------------------------------------------------------------------ check
do_check() {
  echo "== reboot-clean check on $(hostname 2>/dev/null || echo '?') =="
  clock_warn
  local bad=0
  chk() { # label  test-command → FAIL when the command succeeds (i.e. found)
    local label="$1"; shift
    if eval "$*" >/dev/null 2>&1; then echo "  FAIL $label"; bad=1; else echo "  ok   $label"; fi
  }
  local u
  for u in packtug-camera.service packtug-camera-watchdog.service \
           packtug-camera-watchdog.timer wheeltec-robotctl.service; do
    chk "no systemd unit $u" "systemctl list-unit-files --no-legend '$u' 2>/dev/null | grep -q '^$u'"
  done
  chk "no repo crontab line" "crontab -l 2>/dev/null | grep -qE 'start-all\.sh|stack_up\.sh|watchdog_lidar\.sh|watchdog_vpn\.sh'"
  chk "no desktop autostart entry" "[ -e \"\$HOME/.config/autostart/wheeltec-robotctl.desktop\" ]"
  chk "no /usr/local/sbin/packtug-camera-watchdog" "[ -e /usr/local/sbin/packtug-camera-watchdog ]"
  chk "no /etc/wheeltec-robotctl.env" "[ -e /etc/wheeltec-robotctl.env ]"
  chk "no deployed code copy ~/robotctl" "[ -e \"\$HOME/robotctl\" ]"
  chk "no deploy backups ~/robotctl.bak-*" "ls -d \"\$HOME\"/robotctl.bak-*"
  chk "no ~/camera_stream.py" "[ -e \"\$HOME/camera_stream.py\" ]"
  chk "no /tmp/*.log from the robot stack" "ls /tmp/base.log /tmp/lidar.log /tmp/astra.log /tmp/webctl-client.log /tmp/robotctl.log /tmp/nav_stack.log /tmp/nav_map.log /tmp/nav_tf.log /tmp/nav_ekf.log /tmp/nav_filter.log /tmp/nav_saver.log /tmp/realsense_mode.log /tmp/watchdog_vpn.log /tmp/webctl-lidar-watchdog.log 2>/dev/null | grep -q ."
  chk "no /tmp/packtug* scratch" "ls -d /tmp/packtug* 2>/dev/null | grep -q ."
  chk "no repo processes running" "pgrep -f 'robotctl/client[.]py|run_client[.]sh|camera_stream[.]py|navd[.]py|navctl[.]sh|start-all[.]sh'"
  if command -v nmcli >/dev/null 2>&1; then
    if nmcli -t -f NAME connection show 2>/dev/null | grep -qx arm-link; then
      echo "  FAIL NetworkManager profile 'arm-link' (autoconnect) persists"
      bad=1
      echo "       → use 'start.sh --arm-link <iface>' (one boot, no profile) and"
      echo "         remove the profile: sudo nmcli connection delete arm-link"
    else
      echo "  ok   no 'arm-link' NetworkManager profile"
    fi
  fi
  local n
  n="$(ls -1 "$HOME/.ros/log" 2>/dev/null | wc -l | tr -d ' ')"
  echo "  info ~/.ros/log entries: ${n:-0} (start.sh points ROS at <run>/ros/log, so ours never land here)"
  # User data that is deliberately allowed to survive: the hub token and
  # saved maps. They are not repo code, and teardown moves them out of the
  # deployed tree so this check can stay a code/process audit.
  [ -e "$HOME/.config/wheeltec-robotctl.env" ] && \
    echo "  info ~/.config/wheeltec-robotctl.env kept (hub token/user data — not repo code)"
  [ -d "${PACKTUG_DATA_DIR:-$HOME/.local/share/packtug}/maps" ] && \
    echo "  info ${PACKTUG_DATA_DIR:-$HOME/.local/share/packtug}/maps kept (user data; pass --maps to use it)"
  echo
  if [ "$bad" = 0 ]; then
    echo "  PASS — after a reboot this machine holds nothing from this repo."
  else
    echo "  FAIL — remnants found. Clean them:  bash $CODE/teardown.sh"
    exit 1
  fi
}

src_navctl=""
case "$CMD" in
  start)  do_start ;;
  stop)   resolve_run
          for c in "$CODE/navctl.sh" "$RUN/robot/navctl.sh"; do
            [ -x "$c" ] && src_navctl="$c"
          done
          do_stop ;;
  status) resolve_run; do_status ;;
  logs)   do_logs ;;
  check)  do_check ;;
  *)      sed -n '2,38p' "$0" ;;
esac
