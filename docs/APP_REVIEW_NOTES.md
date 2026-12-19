# App Review notes

ADBreeze has no login or server account. It connects to an Android 11 or newer device over the review device's local Wi-Fi network.

## Test setup

1. Put the iPhone or iPad and Android device on the same Wi-Fi network.
2. On Android, enable Developer options and Wireless debugging.
3. Open **Pair device with pairing code** on Android.
4. In ADBreeze, allow Local Network access. On **Devices**, tap **Pair** on the nearby device or **Pair with code**. Confirm the address and pairing port, then enter Android's six-digit code.
5. After pairing, tap **Connect** if the corresponding Bonjour service is available. Otherwise, return to **Devices** and choose **Enter connection port** under **Saved**. Use the address on Android's main Wireless debugging screen.

After connection, Device, Files, Apps, Console, and Screens become available. Console contains Shell and Logs. Screens can save a captured Android screenshot to Photos after the reviewer grants add-only Photos access.

The pairing port and regular Wireless debugging port differ. If Android closes its pairing dialog before step 4, open the dialog again and use the new code and port.

## Local network use

ADBreeze finds Android devices on the local subnet using the following channels.

- Bonjour (`_adb-tls-connect._tcp`, `_adb-tls-pairing._tcp`), declared in `NSBonjourServices`.
- Direct unicast DNS-SD queries for the same two services on UDP port 5353. During discovery, the app queries up to eight local Wi-Fi addresses including the gateway, remembered peers, the first candidate address and ARP neighbours. This can recover dynamic ports when a dual-band hotspot filters multicast.
- SSDP: a UPnP `M-SEARCH` to `239.255.255.250:1900` plus a unicast copy to each address in the subnet, so discovery still works on access points that drop multicast. No multicast entitlement is used.
- A TCP connect probe of port 5555 on the subnet, used when the device runs `adb tcpip` and advertises nothing.
- The Wi-Fi gateway, checked at startup and retried during the delayed sweep if no connection service was found. This is usually the device hosting the hotspot.
- Endpoints the user connected to before.

The app reads the Wi-Fi gateway from `NWPath.gateways` and uses the BSD routing table via `sysctl(CTL_NET, PF_ROUTE, ...)` for the fallback gateway and ARP neighbours. This keeps discovery on the hotspot when the system default route uses cellular or a VPN. The routing table stays on the device.

The SSDP step also fetches the device's UPnP description document over plain HTTP from the device itself, to show its model name. That request never leaves the local network, which is why `NSAllowsLocalNetworking` is set in `NSAppTransportSecurity`. No public host is ever contacted.

The app uses TLS, RSA authentication, SPAKE2 pairing, and AES-GCM as required by Android's wireless ADB protocol. The `ITSAppUsesNonExemptEncryption` flag is set to `true`; complete the export-compliance questions in App Store Connect for the selected distribution regions.
