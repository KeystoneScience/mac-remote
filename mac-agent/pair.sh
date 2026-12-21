#!/bin/zsh
# Shows a QR code that adds this Mac to the iPhone app (Add → Scan code).
#   ./pair.sh          show the code
#   ./pair.sh --copy   copy it instead, to paste on the iPhone (Universal Clipboard)
# The code contains this Mac's access token: anyone who has it and can reach the Mac can control it.
set -euo pipefail
SUPPORT="$HOME/Library/Application Support/MacRemote"
[[ -s "$SUPPORT/token" && -s "$SUPPORT/config.json" ]] || { echo "Run ./install.sh first."; exit 1; }
LINK=$(/usr/bin/python3 - "$SUPPORT" "$(scutil --get ComputerName)" <<'PY'
import json, sys, urllib.parse
support, name = sys.argv[1:]
config = json.load(open(support + "/config.json"))
host = next(a for a in config["bindAddresses"] if a != "127.0.0.1")
token = open(support + "/token").read().strip()
print("macremote://add?" + urllib.parse.urlencode(
    {"name": name, "host": host, "port": config["port"], "token": token}, quote_via=urllib.parse.quote))
PY
)
if [[ "${1:-}" == "--copy" ]]; then
  printf '%s' "$LINK" | pbcopy
  echo "Copied. On the iPhone: Mac Remote → Add → Paste. Then copy something else to clear it."
  exit 0
fi
# The link goes in on stdin so the token never shows up in the process list.
SCRIPT=$(mktemp -d)/qr.swift
trap 'rm -f "$SCRIPT"' EXIT
cat > "$SCRIPT" <<'SWIFT'
import CoreImage
let filter = CIFilter(name: "CIQRCodeGenerator")!
filter.setValue(FileHandle.standardInput.readDataToEndOfFile(), forKey: "inputMessage")
filter.setValue("L", forKey: "inputCorrectionLevel")
let image = filter.outputImage!
let side = Int(image.extent.width)
var pixels = [UInt8](repeating: 255, count: side * side)
CIContext().render(image, toBitmap: &pixels, rowBytes: side, bounds: image.extent, format: .L8, colorSpace: nil)
let margin = 3
func dark(_ x: Int, _ y: Int) -> Bool {
    (0..<side).contains(x) && (0..<side).contains(y) && pixels[y * side + x] < 128
}
for y in stride(from: -margin, to: side + margin, by: 2) {
    var line = "\u{1B}[38;5;16;48;5;231m"  // black on white, whatever the terminal's colors are
    for x in -margin..<(side + margin) {
        line += [["█", "▀"], ["▄", " "]][dark(x, y) ? 0 : 1][dark(x, y + 1) ? 0 : 1]
    }
    print(line + "\u{1B}[0m")
}
SWIFT
printf '%s' "$LINK" | swift "$SCRIPT"
echo
echo "On the iPhone: Mac Remote → Add → Scan code. Keep this code private."
if [[ -t 0 ]]; then
  read -r "?Press Return to clear it from the screen. "
  printf '\e[H\e[2J\e[3J'
fi
