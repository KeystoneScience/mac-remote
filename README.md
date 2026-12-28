# Mac Remote

Control your Mac from your iPhone over [Tailscale](https://tailscale.com). A small agent runs on the Mac, and an iPhone app, widget and Control Center buttons talk to it directly. There is no cloud server in between.

```
iPhone app / widget / Control Center ──Tailscale──▶ agent on your Mac (port 47821)
                                     ◀──Apple push── optional alerts
```

For Linux computers, see the [Linux agent setup and supported controls](linux-agent/README.md).

## What it does

- **Controls:** lock, volume, mute, brightness, keep awake, display on/off, sleep, restart, shut down, find my Mac
- **Media:** what's playing, with play/pause, next and previous
- **Live control:** your Mac's screen with a trackpad and Mac keyboard, edge to edge, on any iPhone. Fold an iPhone Duo halfway and it works like a tiny laptop.
- **View:** webcam and screenshots
- **Send to Mac:** clipboard, links, spoken text, Mac Shortcuts
- **Brightness alerts:** set the brightness to 0 (external monitors go black too) and get a notification if someone at the Mac turns it up, with an optional webcam photo and automatic lock. Photos stay on the Mac and you view them in the app.
- **Battery alerts:** low battery and finished charging
- **Widget:** battery and four buttons: lock, mute and brightness to start with. It follows the iPhone's light or dark appearance. The same four are on the app's home screen: hold one to change it in both places, for example to **Go dark & watch**, which turns into Stop
- **Simple home screen:** the controls you use most, with everything else in **More Controls**. Hold anything there to show it on Home too
- **Control Center buttons:** lock, mute, volume, brightness, play/pause

## Live control

The Mac sends hardware-encoded H.265 video (H.264 as a fallback) at up to 60 frames per second, and lowers the quality by itself on a slow connection. Your touches go back over the same connection.

| iPhone | Layout |
| --- | --- |
| Any iPhone, upright | Mac on top, keyboard and trackpad below. Tap the full-screen button to hide them. |
| Any iPhone, sideways | Full screen, with an optional see-through Mac keyboard |
| iPhone Duo, open | The same as above, on the larger display |
| iPhone Duo, half folded | Mac on the upright half, keyboard and trackpad on the flat half. Held like a book, they sit side by side. |

- **Trackpad:** move to point, tap to click, double-tap to double-click, hold then move to drag, two fingers to scroll, two-finger tap to right-click. In full screen the whole picture is the trackpad. With direct touch (in **⋯**), tap to click, slide to drag, and use the same two-finger tap to right-click.
- **Switch windows:** swipe three fingers left or right to change desktops, up for Mission Control, down for the current app's windows. **⋯** has the same, plus ⌘ Tab.
- **Zoom:** pinch the picture, or tap the arrows to fill the display. The picture follows the pointer, and you can move it while pinching.
- **Modifier keys:** tap ⌘ (or ⇧ ⌃ ⌥) for the next key or click, tap again to keep it on, or hold it while you press another key.
- **Sound:** the Mac's sound plays on your iPhone and the Mac goes quiet until you close live control. **⋯ → Sound** switches to both, or the Mac only. It plays alongside your iPhone's own music, even in silent mode.
- **iPhone keyboard:** use it for other languages and accents. **⋯** also has direct touch, view only, and clipboard copy in both directions.

The Mac keyboard uses the US layout. Live control asks for Face ID or your passcode each time you open it, and shows the main display only.

## What you need

- A Mac on macOS 14 or later, with a full install of [Xcode](https://developer.apple.com/xcode/) (27.1 or later, opened once so it finishes its setup)
- Xcode’s Metal Toolchain for SwiftTerm. Install it in Xcode Settings → Components or run `xcodebuild -downloadComponent MetalToolchain`.
- An iPhone on iOS 18 or later (folding layouts need iOS 27.1)
- Your own free [Tailscale](https://tailscale.com) account (step 1 walks you through it)
- [XcodeGen](https://github.com/yonaskolb/XcodeGen): `brew install xcodegen`
- An Apple account added in Xcode → Settings → Accounts. A free one works for everything except phone alerts, but its builds expire after 7 days. Alerts need the paid Apple Developer Program.

There is no download yet, so you build both apps yourself. No paid certificate is needed. To publish builds for other people, see [RELEASING.md](RELEASING.md).

## Let an AI agent set it up

If you use Claude Code, Codex, Cursor or another coding agent on your Mac, paste this:

```text
Help me set up Mac Remote, which lets me control this Mac from my iPhone:
https://github.com/KeystoneScience/mac-remote

Clone it into a folder I choose, then read README.md and follow AGENTS.md. Do every step
you can yourself and check each one worked before moving on. When you need me, tell me
exactly what to click or tap, one step at a time, and wait for me. That includes signing
in to my own Tailscale account on this Mac and my iPhone, adding my Apple account to
Xcode, and allowing permissions.

Never print, paste, upload or commit my access token, pairing code or local.env files.
Ask me before running anything with sudo, and skip the optional steps unless I ask.
```

You still sign in and approve the prompts yourself. The steps below are the same ones, by hand.

## Install

### 1. Tailscale

[Tailscale](https://tailscale.com) makes a private, encrypted connection between your iPhone and your Mac, so this works from anywhere without opening your Mac to the internet. You use your own account, and nothing goes through this project.

1. **On the Mac,** [download Tailscale](https://tailscale.com/download/mac), open it and follow its setup. Allow the VPN configuration (and the system extension, if macOS asks), then sign in with Google, Apple, Microsoft or GitHub. That creates your free account.
2. **On the iPhone,** install Tailscale from the [App Store](https://tailscale.com/download/ios). Tap **Get Started**, allow the VPN configuration, and tap **Log in**. Use **the same account** as on the Mac.
3. **Check it.** Both devices should be on your [Machines page](https://console.tailscale.com/admin/machines). Your iPhone's name there, such as `my-iphone`, is what the next step needs.

Two settings worth changing:

- **Stay connected:** in Tailscale on the iPhone, tap your profile picture → **VPN On Demand**, turn it on, and choose **Always** for Wi-Fi and cellular. The widget and Control Center buttons need the connection.
- **Don't get signed out:** Tailscale asks devices to sign in again every 180 days by default. To stop that for the Mac, open its **⋯** menu on the Machines page and choose **Disable Key Expiry**.

An iPhone can only use one VPN at a time, so another VPN app will disconnect Tailscale.

### 2. The Mac agent

```sh
git clone https://github.com/KeystoneScience/mac-remote.git
cd mac-remote/mac-agent
cp local.env.example local.env
open -e local.env      # set PHONE_HOST and AGENT_ID
./install.sh
```

**Prefer a normal app?** Run `./build-app.sh` instead, open `dist/Mac-Remote.dmg`, and drag Mac Remote to Applications. It sits in the menu bar and walks you through setup, with no settings file. Use one or the other, not both.

`PHONE_HOST` is your iPhone's machine name in Tailscale. If you leave it out, the script lists your devices. The script builds the agent, starts it at login, creates a random access token, and only accepts connections from that phone.

If Tailscale's **Shields Up** is on, or the macOS firewall blocks the agent, the phone can't connect. Turn Shields Up off and allow "Mac Remote Agent", or use the optional firewall script below.

### 3. The iPhone app

```sh
cd ../ios
cp local.env.example local.env
open -e local.env      # set TEAM_ID and BUNDLE_ID
./configure.sh
xcodegen generate
open MacRemote.xcodeproj
```

Your team ID is on the [Apple Developer membership page](https://developer.apple.com/account). With a free account, find it in Keychain Access: open your "Apple Development" certificate and look for **Organizational Unit**.

In Xcode, choose the **MacRemote** scheme and your iPhone, then press Run. The first time, the iPhone may ask you to turn on Developer Mode and to trust your certificate (Settings → General → VPN & Device Management).

### 4. Mac permissions

If something is missing, the app shows **Mac permissions needed**. Tap **Ask on the Mac**, then allow the prompts there. You can also change them in System Settings → Privacy & Security under "Mac Remote Agent".

| Permission | Used for |
| --- | --- |
| Accessibility | media keys, mouse and keyboard control |
| Screen Recording | screenshots, live screen |
| Camera | webcam, photos with brightness alerts |
| Location | showing the Wi-Fi network name (macOS requires it) |
| Automation | restart and shut down |

### 5. Phone alerts (optional, paid developer account)

1. On [developer.apple.com](https://developer.apple.com/account/resources/authkeys/list), create a key with **Apple Push Notifications service** turned on and download the `.p8` file.
2. In `mac-agent`, give it to the agent, using the same bundle ID as the app:
   ```sh
   ./setup-push.sh ~/Downloads/AuthKey_ABC123DEFG.p8 ABC123DEFG YOURTEAMID com.example.macremote
   ```
3. Remove `PUSH=0` from `ios/local.env`, run `./configure.sh` and `xcodegen generate` again, and reinstall the app.
4. Open the app, allow notifications, and tap **Send a test alert**.

If Xcode can't sign with push automatically, create an App ID with Push Notifications and a development profile for it, then set `APP_PROFILE` in `ios/local.env`.

### 6. Lock down Tailscale access (optional)

```sh
sudo mac-agent/firewall.sh
```

This blocks **all** incoming Tailscale connections to the Mac except the phone's, including SSH and file or screen sharing. Set `SSH_ALLOW_FROM` in `mac-agent/local.env` first if you need SSH over Tailscale. It also turns Shields Up off. Undo it with `sudo mac-agent/firewall.sh --remove`, which turns Shields Up **on**.

## More than one Mac

The cards at the top of the app are your computers. To add one:

1. Set up Tailscale and the agent on that Mac (steps 1 and 2 above), with the same Tailscale account.
2. Run `./pair.sh` in `mac-agent`, or choose **Add to an iPhone…** in the menu bar app. It shows a QR code.
3. In the app, tap **Add → Scan code**. You can also run `./pair.sh --copy` and paste the code, or type the details.

The app checks that the Mac answers before saving it. The code contains that Mac's token, so keep it private. Touch and hold a card to rename or remove a computer. The widget and Control Center buttons control the first one.

Phone alerts from another Mac need `setup-push.sh` run there too.

You can also build Macs into the app: set `REMOTE_SSH_ALIASES` and `REMOTE_DISPLAY_NAMES` in `ios/local.env` and rerun `./configure.sh`. It reads each Mac's token over SSH, so SSH keys must already work.

## Updating and removing

- **Update:** `git pull`, run `mac-agent/install.sh`, then in `ios` run `./configure.sh` and `xcodegen generate`, and run the app again from Xcode.
- **Remove:** if you used the firewall script, run `sudo mac-agent/firewall.sh --remove` first. Then run `mac-agent/uninstall.sh`. Add `--purge` to also delete the token, alert photos and push key.

## Security

Whoever holds the token and can connect from an allowed address can see and control your Mac.

- Traffic is plain HTTP inside Tailscale's encrypted tunnel. The agent listens only on the Mac itself and its Tailscale address, never on Wi-Fi.
- Every request except a data-free health check needs the token.
- The token is built into the app. Don't share your built app, `ios/Shared/RemoteConfig.swift` or either `local.env`. Git ignores those files.
- Macs you add in the app are saved in the iPhone's Keychain, and only Tailscale addresses are accepted.
- To replace the token, delete `~/Library/Application Support/MacRemote/token`, run `install.sh` and `configure.sh`, and reinstall the app. For a Mac you added in the app, run `pair.sh` and scan again instead.

## Troubleshooting

- **The app can't connect:** check that Tailscale is connected on both devices, that they're signed in to the same account, and that the Mac is awake. `curl http://127.0.0.1:47821/health` on the Mac should print `ok`.
- **The phone got a new Tailscale address or name:** update `PHONE_HOST` and rerun `install.sh` (and `firewall.sh`, if you use it).
- **Permissions reset after an update:** this can happen when the agent is signed ad hoc. Set `SIGN_ID` to a real certificate.
- **Log:** `~/Library/Logs/MacRemote.log`

A sleeping Mac can't be woken from the app. Brightness control works on built-in displays only; **Go dark & watch** also blacks out external monitors, and needs the lid open. The button becomes **Stop**, which ends the watch and brings the screens back to how they were. Unlocking the Mac in person does the same; unlocking it from the phone through live control doesn't. The Mac stays awake and unlocked while it's dark, so running apps and automation carry on. Brightness, Now Playing and locking rely on private macOS interfaces, so a macOS update may break them.

The API is documented at the top of [`macremoted.swift`](mac-agent/macremoted.swift).

## License

[MIT](LICENSE)
