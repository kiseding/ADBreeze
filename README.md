# ADBreeze

Native iOS app for Android wireless debugging. Discover a device on the local network, pair with a code, then inspect it, manage packages and files, run a shell, stream logcat, and keep screenshots.

## Features

- Bonjour and unicast mDNS discovery, SSDP, a gateway probe, ARP-neighbour probing, a
  direct subnet sweep, manual host/port connect, pairing codes, and saved devices
- Device properties, battery, and reboot (system, recovery, bootloader)
- Package list, launch, force-stop, clear data, uninstall, and APK install with live upload progress
- Remote files: browse, upload, download, rename, move, create folders and text files, and sort by name, date or size. Long-press a row to copy its path or save a file.
- Streaming `shell,v2` with local command history
- Streaming Logcat with severity presets and text search. Long-press a row to filter by exact PID or tag, then use **…** to export the visible lines to a text file.
- Screenshot capture and an on-device gallery

## Installing an APK from Files

After connecting, open **Apps → Install APK**. The iOS picker shows all file types so providers that do not recognize Android packages can still offer them. Choose one `.apk` file. iOS imports a temporary copy, and ADBreeze checks the filename before uploading it. Android validates the package during installation. The original stays in Files.

## Connecting over a hotspot

Join your Android device's hotspot, allow Local Network access, and open **Devices**. The local IP shown here belongs to the iPhone or iPad. A hotspot can work without Internet access. Check that Android still has Wireless debugging enabled after the network change.

On dual-band hotspots (**Both**), multicast Bonjour announcements may be filtered. ADBreeze also asks the Wi-Fi gateway and a few nearby addresses directly for Android's current connection and pairing ports. Allow several seconds after joining the hotspot. Some Android builds do not publish wireless debugging on the hotspot interface at all.

Keep **Pair device with pairing code** open on Android during first-time pairing. After pairing, tap **Connect** when the matching service appears. If discovery stays empty, close the code dialog on Android and enter the connection port directly on the pairing success screen. Check that the IP matches the main Wireless debugging screen. If it changed, use **Manual connect** with the new IP and port. The code dialog uses a temporary port. Use 5555 only if your device is explicitly configured for it.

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

[Unsigned IPA](.github/workflows/unsigned.yml) builds `ADBreeze-<version>-<build>-unsigned.ipa` for branch pushes and version tags. A short tag such as `v0.1` publishes version `0.1.0` on GitHub with a SHA-256 checksum. Three-part tags also trigger TestFlight. Pull requests run simulator tests. See the [release guide](docs/RELEASE.md) for details.

The IPA is unsigned. GitHub Actions does not have an Apple distribution certificate unless the TestFlight secrets in [docs/RELEASE.md](docs/RELEASE.md) are configured.
