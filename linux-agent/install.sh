#!/bin/sh
# Install as the Linux user who owns the desktop and PipeWire session.
set -eu
umask 077
cd "$(dirname "$0")"
if [ "$(id -u)" = 0 ] || [ "$#" != 2 ]; then
    echo 'Run as your desktop user: ./install.sh PHONE_TAILSCALE_IPV4 headless|physical|virtual|x11' >&2
    exit 1
fi
phone=$1
mode=$2
python3 - "$phone" <<'PY'
import dbus, ipaddress, sys
if ipaddress.ip_address(sys.argv[1]) not in ipaddress.ip_network("100.64.0.0/10"):
    sys.exit("Use the phone's Tailscale IPv4 address.")
PY
command -v tailscale >/dev/null
tailscale ip -4 >/dev/null
command -v wpctl >/dev/null
case "$mode" in
    headless) ;;
    physical|virtual|x11)
        python3 -c 'from PIL import ImageGrab, features; assert features.check_feature("xcb")'
        command -v xdotool >/dev/null
        if [ "$mode" = virtual ]; then
            for cmd in xvfb-run Xvfb xauth xset xsetroot openbox tint2 xterm; do
                command -v "$cmd" >/dev/null || { echo "Missing $cmd" >&2; exit 1; }
            done
        elif [ "$mode" = physical ]; then
            command -v loginctl >/dev/null
        else
            systemctl --user show-environment | grep -q '^DISPLAY=.' || {
                echo "Start this from an X11 desktop with DISPLAY in the user service environment." >&2
                exit 1
            }
        fi ;;
    *) echo 'Choose headless, virtual, or x11.' >&2; exit 1 ;;
esac
conf="$HOME/.config/macremote"
app="$HOME/.local/share/macremote"
units="$HOME/.config/systemd/user"
mkdir -p "$conf" "$app" "$units"
if [ ! -e "$conf/token" ]; then
    python3 -c 'import secrets,sys; open(sys.argv[1],"x").write(secrets.token_hex(32)+"\n")' "$conf/token"
fi
chmod 600 "$conf/token"
install -m 600 agent.py console.py desktop.sh files_api.py monitor_api.py services_api.py terminal_api.py "$app/"
install -m 600 macremote.service "$units/"
printf 'PHONE=%s\nMACREMOTE_DESKTOP=%s\n' "$phone" "$mode" > "$conf/settings"
systemctl --user daemon-reload
systemctl --user enable macremote.service
systemctl --user restart macremote.service
systemctl --user is-active macremote.service
