# Setting up Mac Remote for someone

Instructions for a coding agent helping a user install this on their Mac and iPhone. README.md has the background.

## Rules

- **Secrets:** `~/Library/Application Support/MacRemote/token`, `ios/Shared/RemoteConfig.swift`, both `local.env` files and pairing codes give control of the Mac or identify the user. Never read them into the chat, print, upload or commit them. Don't run `mac-agent/pair.sh` yourself, because its output contains the token; ask the user to run it in their own terminal.
- **The user signs in.** Never ask for their Tailscale, Apple or Mac password in chat.
- **Ask first** before `sudo`, installing Homebrew or other software, or removing anything. Steps marked optional in the README need a request.
- Do one user step at a time. Say what to tap, wait, then verify it.
- Check before you install: a step may already be done.

## 1. Check the Mac

```sh
sw_vers -productVersion        # 14 or later
xcodebuild -version            # 27.1 or later; a full Xcode, not just the command line tools
command -v xcodegen            # missing: brew install xcodegen
```

Xcode comes from the App Store. After installing it, the user opens it once to finish its setup.

## 2. Tailscale (the user's own account)

The command line tool is `tailscale`, or `/Applications/Tailscale.app/Contents/MacOS/Tailscale` (called `$TS` below).

1. Not installed: send the user to https://tailscale.com/download/mac. They open it, allow the VPN configuration, and sign in, which creates a free account.
2. On the iPhone, they install Tailscale from the App Store, tap Get Started, allow the VPN configuration, and log in with **the same account**.
3. Verify:
   ```sh
   $TS status --json | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["BackendState"]); [print(p["DNSName"].split(".")[0], "online" if p["Online"] else "offline") for p in (d["Peer"] or {}).values() if p["OS"]=="iOS"]'
   ```
   It should print `Running` and the iPhone. If the iPhone is missing, it's usually signed in to a different account. If there are several, ask which one is theirs.
4. Suggest VPN On Demand on the iPhone and disabling key expiry for the Mac (README, step 1).

## 3. Mac agent

1. `cp mac-agent/local.env.example mac-agent/local.env`, then set `PHONE_HOST` to the iPhone's name from step 2 and `AGENT_ID` to something unique, such as `com.<their name>.macremote`. Keep `AGENT_ID` the same forever: macOS permissions are tied to it.
2. Run `mac-agent/install.sh`.
3. Verify: `curl -s http://127.0.0.1:47821/health` prints `ok`. The log is `~/Library/Logs/MacRemote.log`.

If the menu bar app from `build-app.sh` is already running, use that instead. Don't install both.

## 4. iPhone app

1. The user adds their Apple account in Xcode → Settings → Accounts. A free one is fine. Then Manage Certificates → + → Apple Development, if there isn't one.
2. Find the team ID (the `OU` value):
   ```sh
   security find-certificate -c "Apple Development" -p | openssl x509 -noout -subject
   ```
3. `cp ios/local.env.example ios/local.env`, then set `TEAM_ID` and a unique `BUNDLE_ID`. Leave `PUSH=0`.
4. `cd ios && ./configure.sh && xcodegen generate`. This builds the user's Mac into the app, so they don't need a pairing code.
5. The user connects the iPhone with a cable, unlocks it, taps Trust, and turns on Developer Mode if asked (Settings → Privacy & Security; the phone restarts).
6. Build and install. Get the device ID from `xcrun devicectl list devices`:
   ```sh
   xcodebuild -project MacRemote.xcodeproj -scheme MacRemote -destination 'id=<device id>' -derivedDataPath build -allowProvisioningUpdates build
   xcrun devicectl device install app --device <device id> build/Build/Products/Debug-iphoneos/MacRemote.app
   ```
   If signing fails, have the user open `MacRemote.xcodeproj` and press Run, which explains the problem and offers a fix.
7. If iOS says the developer isn't trusted, the user allows it in Settings → General → VPN & Device Management.

With a free Apple account the app stops opening after 7 days. Repeat step 6 to renew it.

## 5. Finish

1. The user opens Mac Remote on the iPhone. The card at the top should have a green dot.
2. They tap **Ask on the Mac** under "Mac permissions needed" and allow the prompts on the Mac. Screen Recording may need the agent restarted: run `install.sh` again.
3. They tap **Control Mac live** and confirm they see the screen and can move the pointer.

Tell the user what you installed, what you skipped, and how to remove it (README, "Updating and removing").

## If the phone can't connect

- Tailscale must be connected on both devices, with the same account. Another VPN app on the iPhone disconnects it.
- `PHONE_HOST` must be this iPhone. "rejected connection from" in the log means a different device tried; fix it and rerun `install.sh`.
- Shields Up blocks the phone: `$TS set --shields-up=false`. Ask first, since the user may have turned it on deliberately.
- The macOS firewall may be blocking "Mac Remote Agent" (System Settings → Network → Firewall).
