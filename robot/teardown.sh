#!/usr/bin/env bash
# teardown.sh — remove EVERY trace of this repo from a robot, so that a
# reboot leaves nothing behind that came from packtug-control-panel.
#
#   bash robot/teardown.sh --check          # audit only: what survives a reboot?
#   bash robot/teardown.sh                  # remove repo footprint
#   bash robot/teardown.sh --wipe-data      # + maps + env files (token) — irreversible
#   sudo bash robot/teardown.sh --revert-network   # + NetworkManager (arm-link, AP/Wi-Fi)
#   bash robot/teardown.sh --clean-ros-log  # + ~/.ros/log run dirs from our launches
#
# Default keeps USER data and reversible settings, but moves it OUT of
# ~/robotctl so that `start.sh check` can truthfully report no repo code:
#   kept: maps -> ${PACKTUG_DATA_DIR:-~/.local/share/packtug}/maps,
#         the hub token in ~/.config/wheeltec-robotctl.env (or the newer
#         ~/robotctl/robotctl.env promoted there), the Wi-Fi STA profile,
#         the disabled factory-AP profile, ~/ws_astra, the vendor ROS stack.
# Nothing here touches the STM32 or the vendor ROS install.
#
# Safe to re-run (idempotent). Run it ON the robot:
#   ssh wheeltec@<robot-ip> 'bash ~/robotctl/teardown.sh --check'
set -uo pipefail

KEEP_DATA=1; WIPE_DATA=0; REVERT_NET=0; CLEAN_ROSLOG=0; DRY=0; CHECK=0
for a in "$@"; do
  case "$a" in
    --check)        CHECK=1; DRY=1 ;;
    --dry-run)      DRY=1 ;;
    --wipe-data)    WIPE_DATA=1; KEEP_DATA=0 ;;
    --keep-data)    KEEP_DATA=1 ;;
    --revert-network) REVERT_NET=1 ;;
    --clean-ros-log)  CLEAN_ROSLOG=1 ;;
    -h|--help)      sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "teardown: unknown flag '$a' (--help)" >&2; exit 2 ;;
  esac
done

SUDO=""
[ "$(id -u)" -ne 0 ] && command -v sudo >/dev/null && SUDO="sudo"
# `sudo bash teardown.sh` (the documented --revert-network form) must still
# operate on the INVOKING user's home/crontab/processes, not /root. Derive
# them from SUDO_USER and pin HOME before anything touches ~.
RUN_USER="${SUDO_USER:-$(id -un)}"
if [ "$(id -u)" -eq 0 ] && [ "$RUN_USER" != "root" ]; then
  _run_home="$(getent passwd "$RUN_USER" 2>/dev/null | cut -d: -f6)"
  [ -n "$_run_home" ] && HOME="$_run_home" && export HOME
fi
RUN_UID="$(id -u "$RUN_USER" 2>/dev/null || id -u)"
cron_l()   { if [ "$(id -u)" -eq 0 ] && [ "$RUN_USER" != "root" ]; then crontab -u "$RUN_USER" -l; else crontab -l; fi; }
cron_set() { if [ "$(id -u)" -eq 0 ] && [ "$RUN_USER" != "root" ]; then crontab -u "$RUN_USER" -; else crontab -; fi; }
cron_rm()  { if [ "$(id -u)" -eq 0 ] && [ "$RUN_USER" != "root" ]; then crontab -u "$RUN_USER" -r; else crontab -r; fi; }
DATA_DIR="${PACKTUG_DATA_DIR:-$HOME/.local/share/packtug}"

# We delete ~/robotctl, which is usually where this script is running from.
# Re-exec from /tmp so removing our own folder can never interrupt the run.
SELF="$(cd "$(dirname "$0")" 2>/dev/null && pwd)/$(basename "$0")"
if [ "${_PACKTUG_TEARDOWN:-}" != 1 ]; then
  case "$SELF" in
    "$HOME/robotctl/"*)
      if cp "$SELF" /tmp/.packtug-teardown.sh 2>/dev/null; then
        export _PACKTUG_TEARDOWN=1
        exec bash /tmp/.packtug-teardown.sh "$@"
      fi ;;
  esac
else
  trap 'rm -f /tmp/.packtug-teardown.sh' EXIT
fi
# Our own folder may disappear mid-run; never rely on the starting cwd.
cd / 2>/dev/null || true
[ "$CHECK" = 1 ] && echo "== TEARDOWN CHECK (read-only audit) ==" || echo "== TEARDOWN =="

# Every process pattern is bracketed so this script (bash .../teardown.sh)
# can never match its own pkill — the trap AGENTS.md warns about.
PROC_PATS='[r]obotctl/client\.py|[r]un_client\.sh|[n]avd\.py|[c]amera_stream\.py|[n]avctl\.sh|[s]tart-all\.sh|[p]acktug-camera-watchdog|[w]ebctl_scan_filter|[w]ebctl_tf_repeater|[w]ebctl_navctl_tf|[w]ebctl_navctl_ekf|[w]ebctl_odom_relay'
UNITS=(packtug-camera.service packtug-camera-watchdog.service
       packtug-camera-watchdog.timer wheeltec-robotctl.service)
CRON_PATS='start-all\.sh|stack_up\.sh|watchdog_lidar\.sh|watchdog_vpn\.sh'
# /tmp files this repo writes (NOT cleared by a reboot on Ubuntu 22.04 — /tmp
# is disk-backed here, only systemd-tmpfiles' age policy prunes them).
TMP_FILES=(/tmp/base.log /tmp/lidar.log /tmp/astra.log /tmp/webctl-client.log
           /tmp/robotctl.log /tmp/nav_stack.log /tmp/nav_map.log /tmp/nav_tf.log
           /tmp/nav_ekf.log /tmp/nav_filter.log /tmp/nav_saver.log
           /tmp/realsense_mode.log /tmp/watchdog_vpn.log /tmp/wdvpn.lastbounce
           /tmp/webctl-lidar-watchdog.log)

doit() { # echo + run (unless --check/--dry-run)
  if [ "$DRY" = 1 ]; then echo "  would remove: $*"; return 0; fi
  echo "  - $*"
  eval "$@" 2>/dev/null
}

# ---------------------------------------------------------------- 1. systemd
echo "[1/7] systemd units (start at boot until removed)"
for u in "${UNITS[@]}"; do
  if systemctl list-unit-files --no-legend "$u" 2>/dev/null | grep -q "^$u"; then
    st=$(systemctl is-enabled "$u" 2>/dev/null || echo unknown)
    echo "  found $u (enabled=$st active=$(systemctl is-active "$u" 2>/dev/null || true))"
    if [ "$u" = "packtug-camera.service" ] && [ "$CHECK" = 1 ]; then
      echo "      NOTE: this one is INTENDED boot persistence (D455 bridge :8080)."
    fi
    doit "$SUDO systemctl disable --now $u"
    doit "$SUDO rm -f /etc/systemd/system/$u"
  fi
done
[ -e /usr/local/sbin/packtug-camera-watchdog ] && \
  doit "$SUDO rm -f /usr/local/sbin/packtug-camera-watchdog"
[ -e /etc/wheeltec-robotctl.env ] && \
  doit "$SUDO rm -f /etc/wheeltec-robotctl.env   # from the OPTIONAL systemd unit"
if [ "$DRY" = 0 ]; then
  $SUDO systemctl daemon-reload 2>/dev/null
  $SUDO systemctl reset-failed "${UNITS[@]}" 2>/dev/null
fi

# ---------------------------------------------------------------- 2. cron
echo "[2/7] crontab (this is what resurrects the stack at @reboot)"
if cron_l 2>/dev/null | grep -qE "$CRON_PATS"; then
  cron_l 2>/dev/null | grep -E "$CRON_PATS" | sed 's/^/  found /'
  if [ "$DRY" = 0 ]; then
    kept="$(cron_l 2>/dev/null | grep -vE "$CRON_PATS")"
    if [ -n "$kept" ]; then printf '%s\n' "$kept" | cron_set; else cron_rm 2>/dev/null; fi
    echo "  crontab rewritten without repo lines"
  fi
else
  echo "  none"
fi

# ---------------------------------------------------------- 3. autostart
echo "[3/7] desktop autostart"
for f in "$HOME/.config/autostart/wheeltec-robotctl.desktop"; do
  [ -e "$f" ] && doit "rm -f '$f'"
done

# ---------------------------------------------------------------- 4. procs
echo "[4/7] running repo processes"
live="$(pgrep -U "$RUN_UID" -f "$PROC_PATS" 2>/dev/null | tr '\n' ' ')"
if [ -n "${live// /}" ]; then
  pgrep -a -U "$RUN_UID" -f "$PROC_PATS" 2>/dev/null | sed 's/^/  live  /'
  if [ "$DRY" = 0 ]; then
    # TERM first: client.py flushes zero velocity on SIGTERM (motion-safe).
    pkill -U "$RUN_UID" -f "$PROC_PATS" 2>/dev/null
    sleep 3
    pkill -9 -U "$RUN_UID" -f "$PROC_PATS" 2>/dev/null
    echo "  stopped (vendor base/lidar/ASTRA nodes left alone; they simply"
    echo "         will not come back at boot once the @reboot line is gone)"
  fi
else
  echo "  none"
fi

# ---------------------------------------------------------------- 5. files
echo "[5/7] files in \$HOME and /tmp"
# deploy_robot.py backups: one per deploy, never pruned by the deployer.
baks=( "$HOME"/robotctl.bak-* )
[ -e "${baks[0]:-}" ] && for b in "${baks[@]}"; do doit "rm -rf '$b'"; done
[ -e "$HOME/.robotctl.lock" ] && doit "rm -f '$HOME/.robotctl.lock'"

if [ -e "$HOME/camera_stream.py" ]; then
  echo "  found $HOME/camera_stream.py (copy of robot/camera_stream.py, the"
  echo "        service's ExecStart target)"
  doit "rm -f '$HOME/camera_stream.py'"
fi

if [ -d "$HOME/robotctl" ]; then
  if [ "$WIPE_DATA" = 1 ]; then
    echo "  wiping $HOME/robotctl (--wipe-data: maps + env/token included)"
    doit "rm -rf '$HOME/robotctl'"
  elif [ "$KEEP_DATA" = 1 ]; then
    echo "  keeping USER DATA, moved out of $HOME/robotctl:"
    ls -1 "$HOME/robotctl/maps" 2>/dev/null | sed 's/^/      maps\//'
    for e in "$HOME/robotctl/robotctl.env" "$HOME/.config/wheeltec-robotctl.env"; do
      [ -e "$e" ] && echo "      $e (chmod $(stat -c '%a' "$e" 2>/dev/null || stat -f '%Lp' "$e" 2>/dev/null), holds the hub token)"
    done
    echo "    maps -> $DATA_DIR/maps; env -> $HOME/.config/wheeltec-robotctl.env"
    echo "    ($HOME/robotctl itself is repo code and is removed; use --wipe-data to drop the data too)"
    if [ "$DRY" = 0 ]; then
      # Delete the folder, but only AFTER safety copies verified, so a failed
      # copy can never eat a map. The data now lives OUTSIDE ~/robotctl so
      # `start.sh check` can truthfully say no deployed code copy remains.
      tmp="$(mktemp -d)"
      mkdir -p "$tmp/keep"
      for k in maps robotctl.env; do
        [ -e "$HOME/robotctl/$k" ] && cp -a "$HOME/robotctl/$k" "$tmp/keep/" 2>/dev/null
      done
      ok=1
      [ -e "$HOME/robotctl/maps" ]       && [ ! -d "$tmp/keep/maps" ]        && ok=0
      [ -e "$HOME/robotctl/robotctl.env" ] && [ ! -f "$tmp/keep/robotctl.env" ] && ok=0
      if [ "$ok" = 1 ]; then
        mkdir -p "$DATA_DIR"
        if [ -d "$tmp/keep/maps" ]; then
          if [ -e "$DATA_DIR/maps" ]; then
            cp -a "$tmp/keep/maps/." "$DATA_DIR/maps/" 2>/dev/null || ok=0
          else
            cp -a "$tmp/keep/maps" "$DATA_DIR/maps" 2>/dev/null || ok=0
          fi
        fi
        if [ -f "$tmp/keep/robotctl.env" ]; then
          ENVC="$HOME/.config/wheeltec-robotctl.env"
          if [ ! -f "$ENVC" ]; then
            install -m 600 "$tmp/keep/robotctl.env" "$ENVC" 2>/dev/null || ok=0
          elif cmp -s "$tmp/keep/robotctl.env" "$ENVC"; then
            :
          elif [ "$tmp/keep/robotctl.env" -nt "$ENVC" ]; then
            # The deployed env is newer than ~/.config; keep the old one as
            # user data (outside the repo path) and promote the newer one.
            cp -a "$ENVC" "$DATA_DIR/robotctl.env.old" 2>/dev/null || true
            install -m 600 "$tmp/keep/robotctl.env" "$ENVC" 2>/dev/null || ok=0
          else
            cp -a "$tmp/keep/robotctl.env" "$DATA_DIR/robotctl.env.old" 2>/dev/null || true
          fi
        fi
        if [ "$ok" = 1 ]; then
          rm -rf "$HOME/robotctl"
          echo "    moved maps -> $DATA_DIR/maps (when present)"
          echo "    env kept at $HOME/.config/wheeltec-robotctl.env (chmod 600)"
        else
          echo "    WARNING: data move failed — ~/robotctl left untouched"
        fi
      else
        echo "    WARNING: safety copy of maps/env failed — ~/robotctl left untouched"
      fi
      rm -rf "$tmp"
    fi
  fi
else
  echo "  no ~/robotctl"
fi

for f in "${TMP_FILES[@]}"; do
  case "$f" in /tmp/wdvpn.lastbounce) [ -e "$f" ] && doit "rm -f '$f'" ;;
               *) [ -e "$f" ] && doit "truncate -s 0 '$f' || rm -f '$f'" ;;
  esac
done

if [ "$CLEAN_ROSLOG" = 1 ]; then
  echo "  ~/.ros/log (ROS run dirs from our launches; self-pruned to ~100 runs)"
  doit "rm -rf '$HOME/.ros/log'"
fi

# ---------------------------------------------------------------- 6. network
echo "[6/7] NetworkManager profiles"
if command -v nmcli >/dev/null; then
  if nmcli -t -f NAME connection show 2>/dev/null | grep -qx 'arm-link'; then
    echo "  found profile 'arm-link' (169.254.200.1/16, 100M fd, autoconnect — the UGREEN/arm link)"
    if [ "$REVERT_NET" = 1 ]; then
      doit "$SUDO nmcli connection delete arm-link"
    else
      echo "      kept: deleting it kills the arm link on the next boot. Use --revert-network."
    fi
  fi
  if [ "$REVERT_NET" = 1 ]; then
    while IFS= read -r name; do
      [ -z "$name" ] && continue
      mode="$(nmcli -f 802-11-wireless.mode -g 802-11-wireless.mode connection show "$name" 2>/dev/null || true)"
      [ "$mode" = "ap" ] && doit "$SUDO nmcli connection modify '$name' connection.autoconnect yes"
    done < <(nmcli -t -f NAME connection show 2>/dev/null)
    echo "      factory hotspot re-enabled (Wi-Fi STA profile left in place)"
  fi
else
  echo "  nmcli not found"
fi

# ---------------------------------------------------------------- 7. verify
echo "[7/7] post-teardown verification"
if [ "$DRY" = 1 ]; then
  echo "  (audit mode — nothing was removed; run without --check to remove)"
else
  bad=0
  for u in "${UNITS[@]}"; do
    systemctl list-unit-files --no-legend "$u" 2>/dev/null | grep -q "^$u" \
      && { echo "  STILL PRESENT: /etc/systemd/system/$u"; bad=1; }
  done
  cron_l 2>/dev/null | grep -qE "$CRON_PATS" \
    && { echo "  STILL PRESENT: repo crontab lines"; bad=1; }
  pgrep -U "$RUN_UID" -f "$PROC_PATS" >/dev/null \
    && { echo "  STILL RUNNING: repo processes"; bad=1; }
  ls -d "$HOME"/robotctl.bak-* >/dev/null 2>&1 \
    && { echo "  STILL PRESENT: deploy backups"; bad=1; }
  [ -e "$HOME/camera_stream.py" ] && { echo "  STILL PRESENT: ~/camera_stream.py"; bad=1; }
  if [ "$bad" = 0 ]; then
    echo "  clean — a reboot now boots with no packtug-control-panel service, cron or process."
    [ -e "$DATA_DIR/maps" ] && echo "  (kept: $DATA_DIR/maps — user data, add --wipe-data to drop it)"
    [ -e "$HOME/.config/wheeltec-robotctl.env" ] && echo "  (kept: ~/.config/wheeltec-robotctl.env — hub token/user data)"
    [ "$REVERT_NET" = 0 ] && nmcli -t -f NAME connection show 2>/dev/null | grep -qx arm-link \
      && echo "  (kept: 'arm-link' NetworkManager profile — add --revert-network)"
  else
    echo "  NOT clean; re-run as: sudo bash ~/robotctl/teardown.sh"
    exit 1
  fi
fi
[ "$CHECK" = 1 ] && exit 0
exit 0
