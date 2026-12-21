# Releasing

For whoever publishes builds. People who install a release need no Xcode, certificate or developer account.

## Mac app

Needs a **Developer ID Application** certificate (paid Apple Developer Program).

1. Once: `xcrun notarytool store-credentials macremote` (asks for your Apple Account, team ID and an app-specific password).
2. Put `APP_ID` in `mac-agent/local.env`. Keep it the same for every release, because macOS permissions are tied to it.
3. `APP_VERSION=1.0 ./mac-agent/build-app.sh --notarize macremote`
4. Attach `mac-agent/dist/Mac-Remote.dmg` to a GitHub release.

Without a certificate the same script makes a copy that only opens easily on the Mac that built it.

## iPhone app

iPhones can't install apps from GitHub, so share it with TestFlight or the App Store.

1. **Build it empty:** `EMPTY=1 PUSH=0 ./configure.sh`, then `xcodegen generate`. A normal build contains your own Macs' tokens. Check that `Shared/RemoteConfig.swift` lists no profiles before you archive.
2. In Xcode: Product → Archive → Distribute App → App Store Connect.
3. Turn on a public TestFlight link and add it to the README. Builds expire after 90 days.
4. Rerun `./configure.sh` to get your own build back.

Phone alerts are off in shared builds: they need the publisher's private Apple push key, which can't be shipped to users.
