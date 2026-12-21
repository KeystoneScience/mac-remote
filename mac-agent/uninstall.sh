#!/bin/zsh
# Remove the macremoted LaunchAgent (run `sudo ./firewall.sh --remove` first for the pf rules). Keeps the token
# unless --purge is passed (so the iPhone app keeps working after a reinstall).
set -uo pipefail
HERE=${0:A:h}
[[ -f "$HERE/local.env" ]] && source "$HERE/local.env"
LABEL=${AGENT_ID:-com.example.macremote}
TAILSCALE=${TAILSCALE:-$(command -v tailscale || echo /Applications/Tailscale.app/Contents/MacOS/Tailscale)}

"$TAILSCALE" serve --https=8443 off 2>/dev/null
"$TAILSCALE" serve --tcp=8780 off 2>/dev/null
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null
rm -rf "$HOME/Library/LaunchAgents/$LABEL.plist" "$HOME/Library/Application Support/MacRemote/macremoted" "$HOME/Library/Application Support/MacRemote/Mac Remote Agent.app"
[[ "${1:-}" == "--purge" ]] && rm -rf "$HOME/Library/Application Support/MacRemote"
echo "Removed. If you ran firewall.sh: sudo ${0:A:h}/firewall.sh --remove"
