#!/bin/zsh
# Turn on phone alerts (brightness watch, battery) by giving the agent an APNs auth key.
#
#   ./setup-push.sh ~/Downloads/AuthKey_ABC123DEFG.p8 ABC123DEFG TEAMID com.example.macremote [sandbox|production]
#
# Key: developer.apple.com → Certificates, IDs & Profiles → Keys → + → Apple Push Notifications service.
# The bundle id is the iPhone app's (BUNDLE_ID in ios/local.env). Builds you install from Xcode use
# "sandbox" (the default); TestFlight/App Store builds use "production".
set -euo pipefail
[[ $# -ge 4 ]] || { sed -n '2,8p' "$0"; exit 1; }
KEY=$1 KEY_ID=$2 TEAM_ID=$3 TOPIC=$4 ENVIRONMENT=${5:-sandbox}
SUPPORT="$HOME/Library/Application Support/MacRemote"
[[ "$KEY_ID" =~ '^[A-Z0-9]{10}$' && "$TEAM_ID" =~ '^[A-Z0-9]{10}$' ]] || { echo "Key ID and team ID are 10 characters (A-Z, 0-9)."; exit 1; }
[[ "$TOPIC" =~ '^[A-Za-z0-9.-]+$' ]] || { echo "Bad bundle id."; exit 1; }
[[ "$ENVIRONMENT" == sandbox || "$ENVIRONMENT" == production ]] || { echo "Environment is sandbox or production."; exit 1; }
grep -q "BEGIN PRIVATE KEY" "$KEY" || { echo "$KEY isn't an APNs .p8 key."; exit 1; }

mkdir -p "$SUPPORT"; chmod 700 "$SUPPORT"
(umask 077
 cp "$KEY" "$SUPPORT/apns.p8"
 printf '{"keyID":"%s","teamID":"%s","topic":"%s","environment":"%s"}\n' "$KEY_ID" "$TEAM_ID" "$TOPIC" "$ENVIRONMENT" > "$SUPPORT/apns.json")
echo "Saved. Restarting the agent…"
"${0:A:h}/install.sh" | tail -2
echo "Now open Mac Remote on the iPhone, allow notifications, and tap “Send a test alert”."
echo "You can delete $KEY (a copy is in $SUPPORT, readable only by you)."
