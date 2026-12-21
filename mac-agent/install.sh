#!/bin/zsh
# Build + install the macremoted LaunchAgent. It listens on loopback and on this Mac's
# Tailscale IP, and only answers your phone's Tailscale IP (PHONE_HOST).
# Re-run any time to rebuild/restart. Then run `sudo ./firewall.sh` once (pf + Shields Up).
# Use ./uninstall.sh to remove everything.
#
# Settings come from the environment or mac-agent/local.env (git-ignored), e.g.
#   PHONE_HOST=my-iphone        # the phone's Tailscale machine name (required)
#   AGENT_ID=com.example.macremote   # bundle id / LaunchAgent label (keep it stable: macOS
#                                    # privacy grants are tied to it)
#   SIGN_ID="Developer ID Application: …"  # signing identity (default: first one found, else ad-hoc)
set -euo pipefail

HERE=${0:A:h}
[[ -f "$HERE/local.env" ]] && source "$HERE/local.env"
AGENT_ID=${AGENT_ID:-com.example.macremote}
LABEL=$AGENT_ID
SUPPORT="$HOME/Library/Application Support/MacRemote"
# A real (background, LSUIElement) app bundle so macOS privacy settings can list it.
APP="$SUPPORT/Mac Remote Agent.app"
BIN="$APP/Contents/MacOS/macremoted"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/MacRemote.log"
PORT=47821
TAILSCALE=${TAILSCALE:-$(command -v tailscale || echo /Applications/Tailscale.app/Contents/MacOS/Tailscale)}
if [[ -z "${PHONE_HOST:-}" ]]; then
  echo "Set PHONE_HOST to your iPhone's Tailscale machine name, e.g.  PHONE_HOST=my-iphone ./install.sh"
  echo "(or put PHONE_HOST=... in $HERE/local.env). Devices on your tailnet:"
  "$TAILSCALE" status | awk 'NR>1 && $2 != "" {print "  " $2 "  (" $4 ")"}'
  exit 1
fi
# A stable signing identity keeps macOS privacy grants across rebuilds; ad-hoc works but
# macOS may ask for Camera/Screen Recording/Accessibility again after each rebuild.
if [[ -z "${SIGN_ID:-}" ]]; then
  SIGN_ID=$(security find-identity -v -p codesigning 2>/dev/null \
    | sed -n 's/.*"\(Developer ID Application:.*\)"/\1/p;s/.*"\(Apple Development:.*\)"/\1/p' | head -1)
  SIGN_ID=${SIGN_ID:--}
fi

mkdir -p "$SUPPORT"
chmod 700 "$SUPPORT"

if [[ ! -s "$SUPPORT/token" ]]; then
  (umask 077; openssl rand -hex 32 > "$SUPPORT/token")
  echo "Generated new token."
fi

# This Mac's and the phone's Tailscale addresses.
"$TAILSCALE" status --json | PHONE_HOST=$PHONE_HOST /usr/bin/python3 -c '
import json, os, sys
d = json.load(sys.stdin)
host = os.environ["PHONE_HOST"].lower()
phones = [p for p in d["Peer"].values() if p["HostName"].lower() == host or p["DNSName"].split(".")[0] == host]
if not phones: sys.exit("phone %r not found on tailnet" % host)
me4 = [ip for ip in d["Self"]["TailscaleIPs"] if ":" not in ip][0]
me6 = [ip for ip in d["Self"]["TailscaleIPs"] if ":" in ip][0]
phone4 = [ip for ip in phones[0]["TailscaleIPs"] if ":" not in ip][0]
json.dump({"bindAddresses": ["127.0.0.1", me4], "allowedPeers": ["127.0.0.1", phone4],
           "tailnetIPv6": me6, "port": '$PORT'}, open(sys.argv[1], "w"), indent=2)
print("Mac %s  ->  allows phone %s (%s)" % (me4, phone4, host))
' "$SUPPORT/config.json"

# Phone alerts are sent with APNs: apns.json + apns.p8 (an APNs auth key) in $SUPPORT. See README.
if [[ -s "$SUPPORT/apns.json" && -s "$SUPPORT/apns.p8" ]]; then
  chmod 600 "$SUPPORT/apns.json" "$SUPPORT/apns.p8"
  echo "Phone alerts: on (APNs)."
else
  echo "Phone alerts: off. To turn them on, run ./setup-push.sh (see README)."
fi

echo "Building Mac Remote Agent.app..."
STAGE=$(mktemp -d)/"Mac Remote Agent.app"
mkdir -p "$STAGE/Contents/MacOS"
cp "$HERE/Info.plist" "$STAGE/Contents/Info.plist"
/usr/bin/plutil -replace CFBundleIdentifier -string "$AGENT_ID" "$STAGE/Contents/Info.plist"
swiftc -O -o "$STAGE/Contents/MacOS/macremoted" "$HERE/macremoted.swift"
# Now Playing reader, loaded by /usr/bin/perl (MediaRemote only answers Apple-allowlisted processes).
mkdir -p "$STAGE/Contents/Resources"
clang -O2 -dynamiclib -fobjc-arc -framework AppKit -o "$STAGE/Contents/Resources/libnowplaying.dylib" "$HERE/nowplaying.m"
# Stable signature (same identifier + team) so privacy grants and firewall allowance survive rebuilds.
codesign -f -s "$SIGN_ID" "$STAGE" 2>/dev/null || codesign -f -s - "$STAGE"
echo "Signed with: $SIGN_ID"
rm -rf "$APP"
mv "$STAGE" "$APP"
rm -f "$SUPPORT/macremoted"  # pre-bundle location

cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>$BIN</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardErrorPath</key><string>$LOG</string>
  <key>StandardOutPath</key><string>$LOG</string>
</dict>
</plist>
EOF

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
for attempt in 1 2 3 4 5; do  # bootstrap right after bootout can fail with EIO
  launchctl bootstrap "gui/$(id -u)" "$PLIST" 2>/dev/null && break
  sleep 1
done
sleep 1
curl -fsS "http://127.0.0.1:$PORT/health" >/dev/null && echo "Agent running."

# Earlier versions published through `tailscale serve`, which bypasses the pf rules. Remove it.
"$TAILSCALE" serve --https=8443 off >/dev/null 2>&1 || true
"$TAILSCALE" serve --tcp=8780 off >/dev/null 2>&1 || true

echo "To add this Mac to the iPhone app: $HERE/pair.sh"
echo "Optional, one time: sudo $HERE/firewall.sh"
