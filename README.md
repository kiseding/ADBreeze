# ADBreeze

Native iOS app for Android wireless debugging. Discover a device on the local network, pair with a code, then inspect it, manage packages and files, run a shell, stream logcat, and keep screenshots.

## Features

- Bonjour discovery, SSDP discovery, a gateway probe, ARP-neighbour probing, a
  direct subnet sweep, manual host/port connect, pairing codes, and saved devices
- Device properties, battery, and reboot (system, recovery, bootloader)
- Package list, launch, force-stop, clear data, uninstall, and APK install with live upload progress
- Remote files: browse, upload, download, rename, move, mkdir, and create a text file
- Streaming `shell,v2` with local command history
- Streaming logcat with level and text filters
- Screenshot capture and an on-device gallery

## Connecting over a hotspot

Join your Android device's hotspot, allow Local Network access, and open **Devices**. The local IP shown here belongs to the iPhone or iPad. A hotspot can work without Internet access. Check that Android still has Wireless debugging enabled after the network change.

Keep **Pair device with pairing code** open on Android during first-time pairing. A device advertising only pairing will show **Pair**. After pairing, use **Connect** when the matching service appears. If the hotspot filters Bonjour, open **Manual connect** and paste the current IP and port from Android's main Wireless debugging screen. The code dialog uses a temporary port. Use 5555 only if your device is explicitly configured for it.

Returning from Settings resumes discovery unless you tapped **Pause**. Tap **Scan** or pull down to resume. Older saved records need a successful connection before their last port is offered again.

## Build and test

```sh
xcodegen generate
xcodebuild \
  -project ADBreeze.xcodeproj \
  -scheme ADBreeze \
  -destination 'platform=iOS Simulator,name=iPhone 16' \
  test \
  CODE_SIGNING_ALLOWED=NO \
  -skipMacroValidation \
  -skipPackagePluginValidation
```

An unsigned device IPA (install after you sign it):

```sh
xcodegen generate
BUILD_NUMBER=1 scripts/build-unsigned-ipa.sh
```

## Continuous integration

Every branch push and version tag runs [Unsigned IPA](.github/workflows/unsigned.yml), the only workflow that builds an IPA. The run uploads `ADBreeze-<version>-<build>-unsigned.ipa`. A `vMAJOR.MINOR.PATCH` tag also attaches that IPA to the GitHub release. Pull requests still run unit tests and a generic iOS build. Signed TestFlight uploads stay on the manual `TestFlight` workflow and on version tags, and do not build a second IPA.

The IPA is unsigned. GitHub Actions does not have an Apple distribution certificate unless the TestFlight secrets in [docs/RELEASE.md](docs/RELEASE.md) are configured.
