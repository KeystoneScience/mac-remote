#!/bin/sh
# Executed by xvfb-run, which creates a private Xauthority file.
set -eu
xsetroot -solid '#19324b'
xset s off
openbox &
tint2 >/dev/null 2>&1 &
xterm -title 'Linux Remote' -fa Monospace -fs 15 -geometry 86x26+60+60 -bg '#102034' -fg white &
exec python3 -B "$(dirname "$0")/agent.py" "$@"
