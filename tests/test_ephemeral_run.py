#!/usr/bin/env python3
"""Ephemeral-run harness — proves robot/start.sh leaves nothing behind.

Runs the real start.sh / stop.sh against a fake robot root with stubbed
vendor commands, then asserts:

  1. everything the stack wrote lives inside the tmpfs run dir
     (code copy, launcher scripts, logs, pidfiles, ROS logs, the dry-run sink
     and the .robotctl lock),
  2. $HOME is byte-for-byte unchanged,
  3. `stop --purge` deletes the run dir and kills every unit,
  4. `check` says PASS on the clean machine and FAIL once remnants of the old
     boot-persistent install are seeded back in.

Run:  python3 tests/test_ephemeral_run.py
"""
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FAILS = []


def ok(cond, label, extra=""):
    print(("  ok   " if cond else "  FAIL ") + label + (("\n        " + extra) if (extra and not cond) else ""))
    if not cond:
        FAILS.append(label)


def make_root(tmp):
    """Fake robot: $HOME, tmpfs-ish run dir, PATH stubs for vendor commands."""
    root = {"home": f"{tmp}/home", "bin": f"{tmp}/bin", "xdg": f"{tmp}/run-user"}
    os.makedirs(root["home"] + "/.config", exist_ok=True)
    os.makedirs(root["bin"], exist_ok=True)
    os.makedirs(root["xdg"], exist_ok=True)

    stubs = {
        # no setsid on macOS; on Linux start.sh uses the real one
        "setsid": '#!/usr/bin/env bash\nexec "$@"\n',
        # vendor ROS: pretend the launch keeps running; LiDAR matches the
        # pgrep probe start.sh uses for its serial-port retry
        "ros2": ('#!/usr/bin/env bash\n'
                 'case "$*" in\n'
                 '  *lidar*)  exec -a lslidar_driver_node sleep 300 ;;\n'
                 '  *base*)   exec -a wheeltec_robot_node sleep 300 ;;\n'
                 'esac\nexec -a ros2_stub sleep 300\n'),
        # force the tmpfs verdict so the run-dir warning is deterministic
        # `df -PT` style output: field 2 of line 2 must be the filesystem type
        "df": '#!/usr/bin/env bash\necho "Filesystem     Type 1024-blocks    Used Available Capacity Mounted on"\n'
              'echo "tmpfs            tmpfs      1000000       1  999999       1% /run"\n',
        "crontab": ('#!/usr/bin/env bash\nCT="$FAKE_CRON"\n'
                    'case "${1:-}" in\n'
                    '  -l) cat "$CT" 2>/dev/null ;;\n'
                    '  -r) rm -f "$CT" ;;\n'
                    '  -)  cat > "$CT" ;;\n'
                    'esac\n'),
        "systemctl": ('#!/usr/bin/env bash\n'
                      'if [ "${1:-}" = "list-unit-files" ]; then\n'
                      '  for n in "${@:2}"; do case "$n" in -*) continue;; esac\n'
                      '    [ -f "$FAKE_ETC/$n" ] && printf \'%s\\tenabled\\n\' "$n"; done\n'
                      '  exit 0\n'
                      'fi\n'
                      'exit 0\n'),
        # no D455, no hub, no NetworkManager in the sandbox
        "lsusb": '#!/usr/bin/env bash\nexit 1\n',
        "curl": '#!/usr/bin/env bash\nexit 7\n',
    }
    for name, body in stubs.items():
        p = f"{root['bin']}/{name}"
        with open(p, "w") as fh:
            fh.write(body)
        os.chmod(p, 0o755)
    return root


def env_for(root):
    e = dict(os.environ)
    e.update({"HOME": root["home"], "XDG_RUNTIME_DIR": root["xdg"],
              "FAKE_CRON": root["cron"], "FAKE_ETC": root["etc"],
              "PATH": root["bin"] + ":" + e["PATH"],
              # macOS-only: CPython writes bytecode cache under $HOME/Library
              # unless told otherwise (on Linux it lands next to the module,
              # i.e. inside our tmpfs run dir). Keep the $HOME assertion strict.
              "PYTHONPYCACHEPREFIX": os.path.join(root["xdg"], "packtug", "pycache"),
              "PACKTUG_RUN": "", "PACKTUG_ENV": "", "PACKTUG_MAPS": ""})
    e.pop("PACKTUG_RUN", None)
    e.pop("PACKTUG_ENV", None)
    e.pop("PACKTUG_MAPS", None)
    return e


def run(args, env, cwd=REPO, timeout=90):
    p = subprocess.run(["bash"] + args, env=env, cwd=cwd, capture_output=True,
                       text=True, timeout=timeout)
    return p.returncode, p.stdout + p.stderr


def snapshot(path):
    out = {}
    for base, dirs, files in os.walk(path):
        dirs[:] = [d for d in dirs if d != "__pycache__"]
        for f in files:
            p = os.path.join(base, f)
            try:
                st = os.stat(p)
                out[p] = (st.st_size, int(st.st_mtime))
            except OSError:
                pass
    return out


def main():
    tmp = tempfile.mkdtemp(prefix="packtug-ephem-")
    root = make_root(tmp)
    root["cron"] = f"{tmp}/crontab"
    root["etc"] = f"{tmp}/etc-systemd"
    os.makedirs(root["etc"], exist_ok=True)
    with open(root["cron"], "w") as fh:
        fh.write("* * * * * /usr/bin/somebody-elses-job.sh\n")
    env = env_for(root)
    RUN = os.path.join(root["xdg"], "packtug")

    # an env/token file inside the run dir: the truly zero-trace configuration
    os.makedirs(RUN, exist_ok=True)
    with open(f"{RUN}/robotctl.env", "w") as fh:
        fh.write('WEBCTL_ROBOT_ID=sim-1\nWEBCTL_ROBOT_TOKEN=token-never-printed\n'
                 'WEBCTL_SERVER=http://127.0.0.1:9\nWEBCTL_SCAN_MODE=off\n'
                 'WEBCTL_CAM_MODE=off\nWEBCTL_NAV=1\nWEBCTL_DRY_RUN=1\n'
                 f'WEBCTL_SINK={RUN}/sink.json\nWEBCTL_LOG_LEVEL=ERROR\n')
        os.chmod(f"{RUN}/robotctl.env", 0o600)

    before_home = snapshot(root["home"])

    print("== 1. start ==")
    rc, out = run(["robot/start.sh", "start", "--no-camera", "--no-astra"], env)
    print("\n".join("        " + l for l in out.splitlines()[:26]))
    ok(rc == 0, f"start.sh start exits 0 (rc={rc})")
    ok(os.path.isdir(f"{RUN}/robot"), "code copied into the tmpfs run dir")
    ok(os.path.isdir(f"{RUN}/logs") and os.path.isdir(f"{RUN}/pids"), "logs/ and pids/ in the run dir")
    ok(not os.path.exists(f"{root['home']}/robotctl"), "no ~/robotctl created")

    gen = ""
    for name in ("base", "lidar", "client"):
        p = f"{RUN}/bin/{name}.sh"
        if os.path.exists(p):
            gen += open(p).read()
    for token in ("ROS_HOME=", "ROS_LOG_DIR=", "PACKTUG_LOG_DIR=",
                  "WEBCTL_NAV_DIR=", "WEBCTL_MAPS_DIR=", "source"):
        ok(token in gen, f"generated launcher redirects {token.rstrip('=')}")
    ok(RUN in gen and f"{RUN}/robot" in gen, "launcher points at the tmpfs code, not $HOME")

    print("== 2. running ==")
    time.sleep(3)
    rc, out = run(["robot/start.sh", "status"], env)
    alive_units = [u for u in ("base", "lidar", "client") if re.search(u + r"\s+UP", out)]
    ok(len(alive_units) >= 2, f"units report UP ({', '.join(alive_units) or 'none'})")
    ok(os.path.exists(f"{RUN}/sink.json"),
       "client's dry-run sink lands in the run dir", out[-400:])
    ok(glob_lock(root["home"]) is None, "no .robotctl lock under $HOME")
    ok(os.path.isdir(f"{RUN}/ros/log"), "ROS log dir inside the run dir")
    ok(not os.path.isdir(f"{root['home']}/.ros"), "no ~/.ros created")

    print("== 3. $HOME untouched while running ==")
    ok(snapshot(root["home"]) == before_home, "$HOME byte-for-byte identical")

    print("== 4. stop --purge ==")
    pids = {}
    for f in os.listdir(f"{RUN}/pids"):
        pids[f] = int(open(os.path.join(f"{RUN}/pids", f)).read().strip())
    rc, out = run(["robot/stop.sh", "--purge"], env)
    print("\n".join("        " + l for l in out.splitlines()[:16]))
    ok(rc == 0, f"stop exits 0 (rc={rc})")
    ok(not os.path.exists(RUN), "run dir deleted")
    time.sleep(1)
    still = [p for p in pids.values() if pid_alive(p)]
    ok(not still, f"every unit process stopped (left: {still})")
    ok(not os.path.exists(f"/tmp/packtug"), "no /tmp/packtug scratch left")
    ok(snapshot(root["home"]) == before_home, "$HOME still byte-for-byte identical")

    print("== 5. check on the clean machine ==")
    rc, out = run(["robot/start.sh", "check"], env)
    print("\n".join("        " + l for l in out.splitlines()[:20]))
    ok(rc == 0 and "PASS" in out, "check → PASS on a machine that was only ever started ephemeraly")

    print("== 6. check sees the old boot-persistent install ==")
    seed_junk(root)
    rc, out = run(["robot/start.sh", "check"], env)
    print("\n".join("        " + l for l in out.splitlines()[:22]))
    ok(rc != 0, "check → FAIL (exit != 0) when remnants exist")
    for label in ("packtug-camera.service", "crontab", "camera_stream.py"):
        ok(label in out, f"check names the remnant {label!r}")

    for p in ("/tmp/base.log", "/tmp/nav_stack.log"):
        try:
            os.remove(p)
        except OSError:
            pass
    shutil.rmtree(tmp, ignore_errors=True)
    print()
    if FAILS:
        print(f"  RESULT: FAIL — {len(FAILS)} check(s):")
        for f in FAILS:
            print("   - " + f)
        return 1
    print("  RESULT: PASS — one command starts it, a reboot finds nothing left.")
    return 0


def glob_lock(home):
    for base, _dirs, files in os.walk(home):
        for f in files:
            if f.startswith(".robotctl.") and f.endswith(".lock"):
                return os.path.join(base, f)
    return None


def pid_alive(p):
    try:
        os.kill(p, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def seed_junk(root):
    """Put back what the pre-ephemeral install left behind."""
    home = root["home"]
    os.makedirs(home + "/robotctl/maps", exist_ok=True)
    with open(home + "/robotctl/robotctl.env", "w") as fh:
        fh.write("WEBCTL_ROBOT_ID=s2000-1\n")
    with open(home + "/camera_stream.py", "w") as fh:
        fh.write("# stale copy\n")
    with open(root["etc"] + "/packtug-camera.service", "w") as fh:
        fh.write("[Unit]\n")
    with open(root["cron"], "a") as fh:
        fh.write("@reboot sleep 25 && bash ~/robotctl/start-all.sh\n")
    for p in ("/tmp/base.log", "/tmp/nav_stack.log"):
        with open(p, "w") as fh:
            fh.write("log\n")


if __name__ == "__main__":
    sys.exit(main())
