#!/usr/bin/env python3
"""check_ephemeral.py — prove that `robot/start.sh` cannot leave anything behind.

The promise of robot/start.sh (+ robot/stop.sh, tools/start_robot.sh) is:
one command starts the whole robot, and a reboot finds an untouched machine.
That only holds if nothing in the start path writes to a persistent location,
so this linter says NO to:

  * systemd enable/disable/start, /etc/**, /usr/local/**, autostart entries
  * crontab writes (anything but `crontab -l`), `nmcli connection add|modify`
  * calling the boot-installing scripts (setup_*.sh, start-all.sh, wifi_join.sh)
  * a literal `/tmp/<file>` or `~/robotctl/...` write target that is not
    behind the env redirect (PACKTUG_LOG_DIR / WEBCTL_NAV_DIR / WEBCTL_MAPS_DIR)
    — those are exactly the paths that survive a reboot on this Ubuntu image

and it says YES only when the ephemeral mechanics are actually present
(tmpfs run dir, setsid + pidfiles, ROS log redirect, stop + check verbs).

Run:  python3 tools/check_ephemeral.py          (exit 1 on any violation)
"""
import os
import re
import sys

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

ENTRYPOINTS = ["robot/start.sh", "robot/stop.sh", "tools/start_robot.sh"]
RUNTIME = ["robot/client.py", "robot/navd.py", "robot/camera_stream.py",
           "robot/run_client.sh", "robot/navctl.sh", "robot/watchdog_lidar.sh",
           "robot/watchdog_vpn.sh", "robot/webctl_scan_filter.py",
           "robot/webctl_tf_repeater.py"]

# Anything that makes state survive a reboot.
FORBIDDEN = [
    (r"(?<![\w-])systemctl\s+(enable|disable|start|stop|restart|mask|daemon-reload)\b",
     "mutates systemd state"),
    (r"(?:^|[|;&]|\$\()\s*crontab\s+(?:-r\b|-(?!l)(?=\s|$)|[^-\s|&;>\"]\S*)",
     "writes the crontab"),
    (r"(?<![\w-])nmcli\s+(-t\s+)?(-f\s+\S+\s+)?connection\s+(add|modify|delete|up|down|load|reload)\b",
     "mutates NetworkManager profiles"),
    (r"(?<![\w-])(update-rc\.d|chkconfig|systemd-tmpfiles\s+--create)\b",
     "mutates boot configuration"),
    (r"(?<![\w-])(cp|mv|install|touch|mkdir|ln|tee|chmod|chown|rm)\b[^|;&]*\s[\"']?/(etc|usr/local|var/lib/systemd)/",
     "writes a system path"),
    (r">>?\s*[\"']?/(etc|usr/local|var/lib|lib/systemd)/", "writes under /etc or /usr/local"),
    (r"(?:>>?|install|touch|mkdir|cp|mv|tee|ln|echo|printf)\b[^|;&]*[\"']?[^\s|;&]*\.config/autostart\b",
     "creates an autostart entry"),
    (r"(setup_camera_service|setup_camera_watchdog|setup_arm_link|wifi_join)\.sh",
     "calls a boot-installing script"),
]
# start-all.sh is the cron/@reboot model — the ephemeral entrypoint must not use it.
FORBIDDEN_ENTRYONLY = [(r"(?<![\w-])start-all\.sh", "uses the cron/@reboot entrypoint")]

# Write contexts: `> path`, `>> path`, open(path, "w"/"a"/"ab")
WRITE_CTX = re.compile(r"""(?:>>?\s*|open\(\s*)["']?([^"'\s|&)]+)""")
TMP_LITERAL = re.compile(r"/tmp/[A-Za-z0-9_.$-]+")
HOME_ROBOTCTL = re.compile(r"(?:~|\$HOME)/robotctl/[A-Za-z0-9_.$-]*")
REDIRECTED = re.compile(r"PACKTUG_LOG_DIR|PACKTUG_REALSENSE_LOG|WEBCTL_NAV_DIR|WEBCTL_MAPS_DIR")
MSG_PREFIX = re.compile(r"\b(echo|printf|sed|cat)\b")
COMMENT = re.compile(r"^\s*#")


def code_lines(path):
    """Yield (lineno, text) for lines that can actually execute."""
    in_doc = False
    with open(os.path.join(REPO, path), encoding="utf-8") as fh:
        for i, line in enumerate(fh, 1):
            s = line.rstrip("\n")
            if path.endswith(".py"):
                stripped = s.strip()
                if in_doc:
                    if '"""' in stripped:
                        in_doc = False
                    continue
                if stripped.startswith('#'):
                    continue
                if stripped.startswith('"""'):
                    if not stripped.rstrip('"""').strip() and stripped.count('"""') == 1:
                        in_doc = True
                    continue
            else:
                if COMMENT.match(s) and not s.startswith("#!"):
                    continue
            yield i, s


def is_message(text, m):
    """True when the match is prose inside a print statement, not executed code.

    A match counts as a message only when the command that owns it is
    echo/printf/cat/sed AND nothing before it in the same command segment
    redirects or pipes — otherwise `echo hi > ~/.config/autostart/x` or
    `echo x | crontab -` is a real write, not a comment.
    """
    seg_end = m.end()
    cuts = [text.rfind(x, 0, seg_end) for x in ("|", ";", "&&")]
    i = max(cuts)
    seg_start = i + (2 if i >= 0 and text[i:i + 2] == "&&" else 1) if i >= 0 else 0
    body = text[seg_start:m.start()]
    if re.search(r"[>|]", body):
        return False
    return bool(MSG_PREFIX.match(body.strip()))


def main():
    fails, checks = [], 0

    def check(ok, label):
        nonlocal checks
        checks += 1
        print(("  ok   " if ok else "  FAIL ") + label)
        if not ok:
            fails.append(label)

    print("== ephemeral start path audit ==")
    print("-- no boot-persistent writes --")
    for path in ENTRYPOINTS + RUNTIME:
        entry_only = path in ENTRYPOINTS
        rules = FORBIDDEN + (FORBIDDEN_ENTRYONLY if entry_only else [])
        hits = []
        for lineno, text in code_lines(path):
            for rx, why in rules:
                for m in re.finditer(rx, text):
                    if is_message(text, m):
                        continue
                    hits.append(f"{path}:{lineno}: {m.group(0).strip()[:70]}  ({why})")
        check(not hits, f"{path}: clean")
        for h in hits:
            print("        " + h)

    print("-- runtime writes stay behind an env redirect --")
    for path in RUNTIME:
        hits = []
        for lineno, text in code_lines(path):
            for m in WRITE_CTX.finditer(text):
                target = m.group(1)
                if not (TMP_LITERAL.search(target) or HOME_ROBOTCTL.search(target)):
                    continue
                if REDIRECTED.search(text):
                    continue
                hits.append(f"{path}:{lineno}: writes {target!r} with no PACKTUG_LOG_DIR/WEBCTL_NAV_DIR fallback")
        check(not hits, f"{path}: write targets redirected")
        for h in hits:
            print("        " + h)

    print("-- the ephemeral mechanics are present --")
    sh = open(os.path.join(REPO, "robot/start.sh"), encoding="utf-8").read()
    for rx, label in [
        (r"XDG_RUNTIME_DIR", "run dir resolved from XDG_RUNTIME_DIR (tmpfs)"),
        (r"PACKTUG_RUN", "PACKTUG_RUN override honoured"),
        (r"setsid\s+bash", "units started detached with setsid (own session, group-killable)"),
        (r"pids/\$1\.pid|pidfile\(\)", "pidfiles, so stop is precise (no pkill -f guessing)"),
        (r"ROS_LOG_DIR=", "ROS launch logs redirected out of ~/.ros/log"),
        (r"PACKTUG_LOG_DIR=", "navctl/watchdog/realsense logs redirected out of /tmp"),
        (r"WEBCTL_NAV_DIR=", "navd/navctl home redirected out of ~/robotctl"),
        (r"WEBCTL_MAPS_DIR=", "saved maps redirected out of ~/robotctl/maps"),
        (r"^\s*stop\)", "stop verb"),
        (r"^\s*check\)\s+do_check", "check verb (post-reboot audit)"),
        (r"Persistence audit", "start prints what a reboot would resurrect"),
        (r"tmpfs", "filesystem type of the run dir is verified"),
    ]:
        check(re.search(rx, sh, re.M) is not None, f"robot/start.sh: {label}")

    for path in ("robot/teardown.sh",):
        check(os.path.exists(os.path.join(REPO, path)), f"{path} exists (removes the old install)")

    print()
    if fails:
        print(f"  RESULT: FAIL ({len(fails)} of {checks} checks)")
        print("  The start path can leave state behind — fix it before trusting a reboot.")
        return 1
    print(f"  RESULT: PASS ({checks} checks) — nothing in the start path survives a reboot.")
    print("  Machine-level proof is still `bash robot/start.sh check` after a real reboot.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
