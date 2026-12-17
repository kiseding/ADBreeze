import ComposableArchitecture
import SwiftUI
import UIKit

func deviceGridColumns(_ size: DynamicTypeSize) -> [GridItem] {
    [GridItem(size.isAccessibilitySize ? .flexible() : .adaptive(minimum: 310), spacing: 12, alignment: .top)]
}

struct WirelessPanel: View {
    let store: StoreOf<AppFeature>
    let onPair: (String, UInt16?) -> Void
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var showHelp = false

    private var state: ConnectionFeature.State { store.connection }

    private var status: String {
        if state.discoveryPaused { return "Discovery is paused." }
        if state.localAccessDenied { return "Local Network access needed" }
        if state.waitingForWifi { return "Waiting for Wi-Fi" }
        if !state.discoveredDevices.isEmpty { return "Nearby devices" }
        if state.discoveryFailure != nil { return "Discovery interrupted" }
        return state.isScanning ? "Starting discovery" : "Listening for devices"
    }

    private var color: Color {
        if state.discoveryPaused { return Theme.secondary }
        if state.localAccessDenied || state.waitingForWifi || state.discoveryFailure != nil { return Theme.warning }
        return state.discoveredDevices.isEmpty ? Theme.sky : Theme.accent
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    ZStack {
                        Circle().stroke(color.opacity(0.26), lineWidth: 1)
                        Circle().fill(color.opacity(0.13)).padding(5)
                        Image(systemName: state.localAccessDenied ? "lock.fill" : state.waitingForWifi ? "wifi.slash" : "wifi")
                            .font(.title2.weight(.semibold)).foregroundStyle(color)
                    }
                    .frame(width: 58, height: 58)
                    .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(status.ui).font(.title3.weight(.bold)).foregroundStyle(Theme.cream)
                        if let address = state.wifiAddress {
                            HStack(spacing: 5) {
                                Text("Local IP")
                                Text(verbatim: address).monospacedDigit().textSelection(.enabled)
                            }
                            .font(.caption).foregroundStyle(Theme.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                    if state.isScanning && !state.waitingForWifi {
                        ProgressView().tint(color).controlSize(.small)
                    } else if !state.discoveredDevices.isEmpty {
                        Text(verbatim: String(state.discoveredDevices.count))
                            .font(.system(.title, design: .rounded, weight: .bold)).foregroundStyle(color)
                    }
                }
                if !state.discoveryPaused {
                    if state.localAccessDenied {
                        Text("Allow Local Network in Settings for ADBreeze. Return here to resume discovery.")
                            .font(.subheadline).foregroundStyle(Theme.secondary)
                    } else if let note = state.discoveryHint ?? state.discoveryFailure {
                        Text(verbatim: note).font(.footnote).foregroundStyle(Theme.secondary)
                    } else if state.discoveredDevices.isEmpty {
                        Text("Enable Wireless debugging on Android. For first-time pairing, keep the pairing code visible.")
                            .font(.subheadline).foregroundStyle(Theme.secondary)
                    }
                }
                actionBar
            }
            .padding(16)
            .background(LinearGradient(colors: [color.opacity(0.13), Theme.panel], startPoint: .topLeading, endPoint: .bottomTrailing),
                        in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(color.opacity(0.28)) }

            if !state.discoveredDevices.isEmpty {
                LazyVGrid(columns: deviceGridColumns(typeSize), spacing: 12) {
                    ForEach(state.discoveredDevices) { device in deviceCard(device) }
                }
            } else if !state.discoveryPaused {
                DisclosureGroup(isExpanded: $showHelp) {
                    VStack(alignment: .leading, spacing: 12) {
                        tip("wifi", "Join the device hotspot or use the same Wi-Fi. The hotspot may have no Internet access.")
                        tip("switch.2", "Check that Android still shows Wireless debugging as on. Some devices turn it off when the network changes.")
                        tip("keyboard", "If the hotspot filters Bonjour, use Manual connect with the address shown by Android.")
                        if !state.localAccessDenied { settingsButton }
                    }
                    .padding(.top, 10)
                } label: {
                    Label("Can't find your device?", systemImage: "questionmark.circle")
                        .font(.subheadline.weight(.semibold)).frame(minHeight: 42)
                }
                .tint(Theme.sky)
                .padding(.horizontal, 4)
            }
        }
    }

    private func tip(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol).foregroundStyle(Theme.sky).frame(width: 20)
            Text(text.ui).foregroundStyle(Theme.secondary).frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.footnote)
    }

    private var settingsButton: some View {
        PillButton(title: "Open Settings", systemImage: "gearshape", expands: true) {
            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        }
    }

    private var actionBar: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            if state.localAccessDenied && !state.discoveryPaused { settingsButton }
            PillButton(title: state.discoveryPaused ? "Scan" : "Rescan", systemImage: "arrow.clockwise",
                       role: state.localAccessDenied ? .secondary : .primary, expands: true) {
                store.send(.connection(.startDiscovery))
            }
            if !state.discoveryPaused && !state.localAccessDenied {
                PillButton(title: "Pause", systemImage: "pause.fill", role: .secondary) {
                    store.send(.connection(.stopDiscovery))
                }
            }
        }
    }

    private func deviceCard(_ device: DiscoveredDevice) -> some View {
        let active = state.connectedDevice?.id == device.id && state.connectionState == .connected
        let pairingOnly = device.port == nil
        let primaryPair = pairingOnly || (!device.isPaired && device.pairingPort != nil)
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        return LabCard(padding: 14) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    Image(systemName: pairingOnly ? "link" : "display")
                        .font(.title3).foregroundStyle(Theme.accent)
                        .frame(width: 42, height: 42)
                        .background(Theme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: device.name.isEmpty ? device.host : device.name)
                            .font(.headline).foregroundStyle(Theme.cream).lineLimit(2).truncationMode(.middle)
                        Text(verbatim: WirelessDiscovery.address(device.host, port: device.port))
                            .font(.caption.monospaced()).foregroundStyle(Theme.secondary).textSelection(.enabled)
                    }
                }
                layout {
                    Text(verbatim: device.source.label).foregroundStyle(Theme.sky)
                    if pairingOnly { Text("Pairing only").foregroundStyle(Theme.warning) }
                    else if active { Text("Connected").foregroundStyle(Theme.accent) }
                    else if device.isPaired { Text("Paired").foregroundStyle(Theme.accent) }
                    if let port = device.pairingPort {
                        HStack(spacing: 4) {
                            Text("Pairing port").foregroundStyle(Theme.secondary)
                            Text(verbatim: String(port)).monospacedDigit().foregroundStyle(Theme.cream)
                        }
                    }
                }
                .font(.caption.weight(.medium))
                if !active {
                    layout {
                        if primaryPair { pairButton(device, primary: true) }
                        if !pairingOnly {
                            PillButton(title: "Connect", systemImage: "bolt.fill", role: primaryPair ? .secondary : .primary,
                                       isLoading: state.connectingTo?.id == device.id,
                                       disabled: state.connectionState == .connecting, expands: true) {
                                store.send(.connection(.connect(device)))
                            }
                        }
                        if !primaryPair && device.pairingPort != nil { pairButton(device, primary: false) }
                    }
                }
            }
        }
    }

    private func pairButton(_ device: DiscoveredDevice, primary: Bool) -> some View {
        PillButton(title: "Pair", systemImage: "link", role: primary ? .primary : .secondary,
                   disabled: state.connectionState == .connecting, expands: true) {
            onPair(device.host, device.pairingPort)
        }
    }
}
