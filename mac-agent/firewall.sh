#!/bin/zsh
# Run with sudo. Lets ONLY the phone reach this Mac over Tailscale:
#   1. pf anchor com.apple/macremote: block every inbound tailnet connection to this Mac
#      except phone -> macremoted port. (LAN/Wi-Fi traffic is not touched.)
#   2. LaunchDaemon re-applies the anchor at boot.
#   3. macOS firewall: allow the signed macremoted binary.
#   4. Only then turn Tailscale Shields Up off (it blocks everything, including the phone).
#
#   sudo ./firewall.sh           install / refresh
#   sudo ./firewall.sh --remove  remove rules and turn Shields Up back on
#
# Optional, in mac-agent/local.env: SSH_ALLOW_FROM="100.x.y.z ..." lets those tailnet IPs
# keep SSH (port 22) access to this Mac. AGENT_ID must match the one install.sh used.
set -euo pipefail
HERE=${0:A:h}
# Read only the two settings we need (this script runs as root; don't source the file).
local_setting() { [[ -f "$HERE/local.env" ]] && sed -n "s/^$1=[\"']\{0,1\}\([^\"']*\)[\"']\{0,1\}\$/\1/p" "$HERE/local.env" | tail -1; }
AGENT_ID=$(local_setting AGENT_ID); AGENT_ID=${AGENT_ID:-com.example.macremote}
SSH_ALLOW_FROM=$(local_setting SSH_ALLOW_FROM)
[[ "$AGENT_ID" =~ '^[A-Za-z0-9.-]+$' ]] || { echo "Bad AGENT_ID"; exit 1; }

[[ $EUID -eq 0 ]] || { echo "Run with sudo: sudo $0 $*"; exit 1; }
USER_HOME=$(dscl . -read "/Users/${SUDO_USER:?run via sudo}" NFSHomeDirectory | awk '{print $2}')
CONFIG="$USER_HOME/Library/Application Support/MacRemote/config.json"
BIN="$USER_HOME/Library/Application Support/MacRemote/Mac Remote Agent.app"
ROOT_DIR="/Library/Application Support/MacRemoteFirewall"
RULES="$ROOT_DIR/pf.rules"
APPLY="$ROOT_DIR/apply.sh"
DAEMON=$AGENT_ID.pf
DAEMON_PLIST="/Library/LaunchDaemons/$DAEMON.plist"
ANCHOR=com.apple/macremote
FW=/usr/libexec/ApplicationFirewall/socketfilterfw
TAILSCALE=$(command -v tailscale || echo /Applications/Tailscale.app/Contents/MacOS/Tailscale)

if [[ "${1:-}" == "--remove" ]]; then
  /sbin/pfctl -a "$ANCHOR" -F all 2>/dev/null || true
  launchctl bootout "system/$DAEMON" 2>/dev/null || true
  rm -f "$DAEMON_PLIST"; rm -rf "$ROOT_DIR"
  $FW --remove "$BIN" >/dev/null 2>&1 || true
  sudo -u "$SUDO_USER" "$TAILSCALE" set --shields-up=true
  echo "Removed firewall rules; Shields Up is back on."
  exit 0
fi

[[ -f "$CONFIG" ]] || { echo "Missing $CONFIG — run ./install.sh first (without sudo)."; exit 1; }

# Read + strictly validate addresses (this file is user-writable; rules become root-owned).
# Every non-loopback allowedPeer is a phone; PHONES is a comma-separated list.
read MY4 MY6 PHONES PORT SSH_FROM <<<"$(/usr/bin/python3 -c '
import ipaddress, json, sys
c = json.load(open(sys.argv[1]))
ssh = [str(ipaddress.IPv4Address(ip)) for ip in sys.argv[2].replace(",", " ").split()]
my4 = str(ipaddress.IPv4Address(c["bindAddresses"][1]))
my6 = str(ipaddress.IPv6Address(c["tailnetIPv6"]))
phones = [str(ipaddress.IPv4Address(p)) for p in c["allowedPeers"] if p != "127.0.0.1"]
assert phones, "no phone in allowedPeers"
port = int(c["port"]); assert 0 < port < 65536
for ip in [my4] + phones + ssh: assert ipaddress.IPv4Address(ip) in ipaddress.IPv4Network("100.64.0.0/10")
print(my4, my6, ",".join(phones), port, ",".join(ssh) or "-")
' "$CONFIG" "$SSH_ALLOW_FROM")"

SSH_RULES=""
if [[ "$SSH_FROM" != "-" ]]; then
  for ip in ${(s:,:)SSH_FROM}; do
    SSH_RULES+="pass in quick inet proto tcp from $ip to \$my4 port 22 keep state"$'\n'
  done
fi

mkdir -p "$ROOT_DIR"; chown root:wheel "$ROOT_DIR"; chmod 755 "$ROOT_DIR"
cat > "$RULES" <<EOF
# MacRemote: only the phones may open connections to this Mac over Tailscale.
my4 = "$MY4"
my6 = "$MY6"
phones = "{ ${PHONES//,/ } }"
pass in quick on lo0 all
pass out quick inet from \$my4 to any keep state
pass out quick inet6 from \$my6 to any keep state
pass in quick inet proto tcp from \$phones to \$my4 port $PORT keep state
${SSH_RULES}block drop in quick inet to \$my4
block drop in quick inet6 to \$my6
EOF

cat > "$APPLY" <<'EOF'
#!/bin/sh
# Make sure Apple's main ruleset (with the com.apple/* anchor point) is loaded, then ours.
/sbin/pfctl -s rules 2>/dev/null | grep -q 'anchor "com.apple/\*"' || /sbin/pfctl -q -f /etc/pf.conf
/sbin/pfctl -q -a com.apple/macremote -f "/Library/Application Support/MacRemoteFirewall/pf.rules"
/sbin/pfctl -s info 2>/dev/null | grep -q "Status: Enabled" || /sbin/pfctl -q -E
EOF
chown root:wheel "$RULES" "$APPLY"; chmod 644 "$RULES"; chmod 755 "$APPLY"

cat > "$DAEMON_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$DAEMON</string>
  <key>ProgramArguments</key><array><string>$APPLY</string></array>
  <key>RunAtLoad</key><true/>
  <key>StartInterval</key><integer>300</integer>
</dict>
</plist>
EOF
chown root:wheel "$DAEMON_PLIST"; chmod 644 "$DAEMON_PLIST"
launchctl bootout "system/$DAEMON" 2>/dev/null || true
launchctl bootstrap system "$DAEMON_PLIST"
sleep 1
"$APPLY"
echo "pf rules active:"; /sbin/pfctl -a "$ANCHOR" -s rules

if [[ -x "$BIN" ]]; then
  $FW --add "$BIN" >/dev/null && $FW --unblockapp "$BIN" >/dev/null && echo "macOS firewall: macremoted allowed."
fi

sudo -u "$SUDO_USER" "$TAILSCALE" set --shields-up=false
echo "Shields Up off. Only ${PHONES//,/ and } can reach this Mac over Tailscale (port $PORT)."
