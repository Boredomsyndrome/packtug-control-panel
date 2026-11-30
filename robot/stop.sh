#!/usr/bin/env bash
# stop.sh — shorthand for `start.sh stop`. Add --purge to also delete the
# tmpfs run dir (logs, pidfiles, the copied code) right now.
#
#   bash stop.sh            stop everything this stack started
#   bash stop.sh --purge    + delete the run dir
#
# A reboot deletes that run dir by itself; nothing else was ever written.
exec bash "$(cd "$(dirname "$0")" 2>/dev/null && pwd)/start.sh" stop "$@"
