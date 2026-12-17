import ComposableArchitecture
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct DevicesView: View {
    @Bindable var store: StoreOf<AppFeature>
    @State private var manualHost = ""
    @State private var manualPort = ""
    @State private var manualRecord: PairedDevice?
    @State private var showManual = false
    @State private var showIdentity = false
    @State private var forgetting: PairedDevice?
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var manualError: String?
    @State private var showPairing = false
    @State private var confirmReset = false
    @State private var showKeyImporter = false
    @State private var keyImportError: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if store.connection.connectionState == .connected || store.connection.connectionState == .connecting {
                    ConnectionStrip(state: store.connection.connectionState,
                                    device: store.connection.connectingTo ?? store.connection.connectedDevice)
                }
                ErrorBanner(message: store.connection.errorMessage)
                WirelessPanel(store: store, onPair: beginPairing)
                quickActions
                if !store.connection.pairedDevices.isEmpty { savedCard }
                DisclosureGroup(isExpanded: $showIdentity) {
                    identityCard.padding(.top, 10)
                } label: {
                    sectionTitle("This iPhone's ADB identity", symbol: "key.fill")
                        .frame(minHeight: 44)
                }
                .tint(Theme.secondary)
            }
            .padding(16)
            .readableWidth(950)
        }
        .navigationTitle("Devices")
        .labScreen()
        .connectionToolbar(store)
        .refreshable {
            store.send(.connection(.startDiscovery))
        }
        .sheet(isPresented: $showManual) { manualSheet }
        .confirmationDialog("Forget this device?", isPresented: Binding(
            get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }
        ), titleVisibility: .visible, presenting: forgetting) { device in
            Button("Forget", role: .destructive) { store.send(.connection(.forgetDevice(device.id))) }
            Button("Cancel", role: .cancel) {}
        } message: { device in Text(verbatim: device.displayName) }
        // The reducer decides what to copy; the pasteboard belongs to UIKit.
        .task(id: store.connection.identityClipboard) {
            guard let text = store.connection.identityClipboard else { return }
            UIPasteboard.general.string = text
            store.send(.connection(.identityClipboardCopied))
        }
        .fileImporter(
            isPresented: $showKeyImporter,
            allowedContentTypes: keyImporterTypes
        ) { result in
            importKey(result)
        }
        .sheet(isPresented: $showPairing, onDismiss: {
            store.send(.pairing(.cancel))
        }) {
            PairingSheet(store: store)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .confirmationDialog(
            "Forget the saved ADB identity?",
            isPresented: $confirmReset,
            titleVisibility: .visible
        ) {
            Button("Reset identity", role: .destructive) {
                store.send(.connection(.resetIdentity))
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Paired Android devices will need a new pairing code. Saved names on this iPhone are cleared.")
        }
    }

    private var quickActions: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            shortcut("Pair with code", symbol: "number.square", color: Theme.accent) {
                let options = store.connection.discoveredDevices.filter { $0.pairingPort != nil }
                let only = options.count == 1 ? options.first : nil
                beginPairing(host: only?.host ?? "", port: only?.pairingPort)
            }
            shortcut("Manual connect", symbol: "keyboard", color: Theme.sky) {
                openManual(host: "", port: nil)
            }
        }
    }

    private func shortcut(_ title: String, symbol: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol).font(.title3).foregroundStyle(color)
                Text(title.ui).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.cream)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 58)
            .background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: 16))
            .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(color.opacity(0.25)) }
        }
        .buttonStyle(.plain)
        .disabled(store.connection.connectionState == .connecting)
    }

    private var manualSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Copy IP address & port from the main Wireless debugging screen. The code dialog uses a separate port.")
                        .font(.subheadline).foregroundStyle(Theme.secondary)
                    field("IP address or IP:port", text: $manualHost, keyboard: .asciiCapable)
                    field("Connection port", text: $manualPort, keyboard: .numberPad)
                    Button("Use port 5555") { manualPort = "5555" }
                        .font(.footnote.weight(.medium)).frame(minHeight: 44)
                    ErrorBanner(message: manualError)
                    PillButton(title: "Connect", systemImage: "bolt.horizontal", expands: true) { connectManually() }
                }
                .padding(20)
            }
            .onChange(of: manualHost) { previous, input in
                manualError = nil
                if WirelessDiscovery.isBulkEdit(from: previous, to: input),
                   let parsed = WirelessDiscovery.manualEndpoint(host: input, port: "") {
                    manualHost = parsed.host
                    manualPort = String(parsed.port)
                }
            }
            .onChange(of: manualPort) { _, _ in manualError = nil }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Manual connect")
            .labScreen()
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { showManual = false } } }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .preferredColorScheme(.dark)
    }

    private var savedCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("Saved", symbol: "checkmark.seal")
            LazyVGrid(columns: deviceGridColumns(typeSize), spacing: 12) {
                ForEach(store.connection.pairedDevices) { device in savedRow(device) }
            }
        }
    }

    private func savedRow(_ device: PairedDevice) -> some View {
        let target = WirelessDiscovery.reconnectTarget(for: device, nearby: store.connection.discoveredDevices)
        let live = target?.source == .bonjour ? target : nil
        let address = WirelessDiscovery.address(target?.host ?? device.lastHost, port: target?.port)
        return LabCard(padding: 14) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: device.displayName).font(.headline).lineLimit(2)
                        Text(verbatim: address).font(.caption.monospaced()).foregroundStyle(Theme.secondary)
                            .textSelection(.enabled)
                    }
                    Spacer(minLength: 4)
                    Menu {
                        Button("Manual connect", systemImage: "keyboard") {
                            openManual(host: live?.host ?? device.lastHost, port: target?.port, record: device)
                        }
                        Button("Pair again", systemImage: "link") {
                            beginPairing(host: live?.host ?? device.lastHost, port: live?.pairingPort)
                        }
                        Button("Forget", systemImage: "trash", role: .destructive) { forgetting = device }
                    } label: {
                        Image(systemName: "ellipsis.circle").font(.title3).frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("More")
                }
                if let current = store.connection.connectedDevice, device.matches(current.id), store.connection.connectionState == .connected {
                    Label("Connected", systemImage: "checkmark.circle.fill").foregroundStyle(Theme.accent)
                } else if device.requiresPairing {
                    PillButton(title: "Pair again", systemImage: "link", role: .secondary, expands: true) {
                        beginPairing(host: live?.host ?? device.lastHost, port: live?.pairingPort)
                    }
                } else if let target {
                    PillButton(title: live == nil ? "Try last address" : "Connect", systemImage: "bolt.horizontal",
                               role: .secondary, disabled: store.connection.connectionState == .connecting, expands: true) {
                        store.send(.connection(.connect(target)))
                    }
                } else {
                    PillButton(title: "Enter connection port", systemImage: "keyboard", role: .secondary, expands: true) {
                        openManual(host: device.lastHost, port: nil, record: device)
                    }
                }
            }
        }
    }

    private func field(_ title: String, text: Binding<String>, keyboard: UIKeyboardType) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.ui)
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.tertiary)
            TextField(title.ui, text: text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(keyboard)
                .font(.body.monospaced())
                .foregroundStyle(Theme.cream)
                .padding(12)
                .background(Theme.panel, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    private var identityCard: some View {
        LabCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("Import the adbkey from your computer to skip re-authorizing, or export this one before reinstalling.")
                    .font(.caption)
                    .foregroundStyle(Theme.secondary)
                Text(verbatim: store.connection.identityFingerprint ?? String(localized: "No key yet"))
                    .font(.caption2.monospaced())
                    .foregroundStyle(store.connection.identityFingerprint == nil ? Theme.tertiary : Theme.cream)
                    .lineLimit(2)
                    .truncationMode(.middle)
                let keys = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
                keys {
                    PillButton(title: "Public key", systemImage: "doc.on.doc", role: .secondary, expands: true) {
                        keyImportError = nil
                        store.send(.connection(.copyPublicKey))
                    }
                    PillButton(title: "Private key", systemImage: "key", role: .secondary, expands: true) {
                        keyImportError = nil
                        store.send(.connection(.exportIdentityKey))
                    }
                }
                PillButton(title: "Import key from file", systemImage: "square.and.arrow.down", role: .secondary, expands: true) {
                    keyImportError = nil
                    showKeyImporter = true
                }
                if let note = store.connection.identityNote {
                    identityNoteView(note)
                        .font(.caption)
                }
                if let keyImportError {
                    Text(verbatim: keyImportError)
                        .font(.caption)
                        .foregroundStyle(Theme.danger)
                }
                PillButton(title: "Reset this iPhone's ADB identity", systemImage: "key.slash", role: .danger, expands: true) {
                    confirmReset = true
                }
            }
        }
    }

    @ViewBuilder
    private func identityNoteView(_ note: ConnectionFeature.IdentityNote) -> some View {
        switch note {
        case .privateKeyCopied:
            Text("Private key copied. Paste it into a .pem file to keep a backup.")
                .foregroundStyle(Theme.info)
        case .keyImported:
            Text("Key imported. The device will ask for authorization again.")
                .foregroundStyle(Theme.info)
        case .failed(let error):
            Text(verbatim: error.localizedDescription)
                .foregroundStyle(Theme.danger)
        }
    }

    /// `.pem` has no registered system type, so the picker also offers plain
    /// text and raw data — an `adbkey` or `adbkey.pub` picked from Files.
    private var keyImporterTypes: [UTType] {
        [UTType(filenameExtension: "pem") ?? .plainText, .plainText, .data]
    }

    private func importKey(_ result: Result<URL, Error>) {
        switch result {
        case .failure(let error):
            // Cancelling the picker is not a failure worth a red line.
            if (error as? CocoaError)?.code != .userCancelled {
                keyImportError = error.localizedDescription
            }
        case .success(let url):
            do {
                let staged = try ImportStaging.copySecurityScopedFile(url)
                defer { ImportStaging.removeCopy(staged) }
                let text = try String(contentsOf: staged, encoding: .utf8)
                store.send(.connection(.importIdentityKey(text)))
            } catch {
                keyImportError = error.localizedDescription
            }
        }
    }

    private func sectionTitle(_ title: String, symbol: String) -> some View {
        Label(title.ui, systemImage: symbol)
            .font(.headline)
            .foregroundStyle(Theme.cream)
    }

    private func openManual(host: String, port: UInt16?, record: PairedDevice? = nil) {
        manualRecord = record
        manualHost = host
        manualPort = port.map { String($0) } ?? ""
        manualError = nil
        showManual = true
    }

    private func connectManually() {
        guard let endpoint = WirelessDiscovery.manualEndpoint(host: manualHost, port: manualPort) else {
            manualError = "Enter a host and a port from 1 to 65535."
            return
        }
        if store.connection.discoveredDevices.contains(where: { $0.host == endpoint.host && $0.pairingPort == endpoint.port }) {
            manualError = "This is a pairing port. Use the connection port from Wireless debugging."
            return
        }
        manualError = nil
        showManual = false
        let device: DiscoveredDevice
        if let advertised = store.connection.discoveredDevices.first(where: {
            $0.source == .bonjour && WirelessDiscovery.endpoint(for: $0) == endpoint
        }) {
            device = advertised
        } else if let record = manualRecord, endpoint.host == record.lastHost,
                  !store.connection.discoveredDevices.contains(where: {
                      $0.source == .bonjour && $0.host == endpoint.host && $0.port != nil && !record.matches($0.id)
                  }) {
            // Only associate a manual connection with a record explicitly selected in Saved.
            device = discovered(from: record, port: endpoint.port)
        } else {
            device = DiscoveredDevice(id: "manual-\(UUID().uuidString)", name: endpoint.host,
                                      host: endpoint.host, port: endpoint.port, isPaired: false)
        }
        store.send(.connection(.connect(device)))
    }

    private func beginPairing(host: String, port: UInt16?) {
        store.send(.pairing(.prepare(host: host, port: port)))
        showPairing = true
    }

    private func discovered(from device: PairedDevice, port: UInt16) -> DiscoveredDevice {
        DiscoveredDevice(
            id: device.guid.isEmpty ? device.id.uuidString : device.guid,
            name: device.displayName,
            host: device.lastHost,
            port: port,
            isPaired: !device.requiresPairing,
            pairingPort: nil
        )
    }

}

#if DEBUG
#Preview("附近设备 · 中文") {
    let store = Store(initialState: AppFeature.State()) { AppFeature() }
    let host = "192.0.2.1"
    let nearby = DiscoveredDevice(id: "adb-preview", name: "Android Tablet", host: host,
                                  port: 39101, isPaired: true, source: .bonjour)
    let code = WirelessService(name: "Android TV", host: "192.0.2.2", port: 37001)
    let rows = WirelessDiscovery.rows(connect: [nearby], pairing: [code.host: code])
    NavigationStack { DevicesView(store: store) }
        .environment(\.locale, Locale(identifier: "zh-Hans"))
        .preferredColorScheme(.dark)
        .tint(Theme.accent)
        .onAppear {
            store.send(.connection(.discoveryEvent(.wifi(address: "192.0.2.7"))))
            store.send(.connection(.discoveryEvent(.devices(rows))))
        }
}

#Preview("本地网络权限 · 大字号") {
    let store = Store(initialState: AppFeature.State()) { AppFeature() } withDependencies: {
        $0.deviceDiscoveryClient.stop = {}
    }
    NavigationStack { DevicesView(store: store) }
        .environment(\.locale, Locale(identifier: "zh-Hans"))
        .dynamicTypeSize(.accessibility1)
        .preferredColorScheme(.dark)
        .tint(Theme.accent)
        .onAppear { store.send(.connection(.discoveryEvent(.permissionDenied))) }
}
#endif

private struct PairingSheet: View {
    @Bindable var store: StoreOf<AppFeature>
    @Environment(\.dismiss) private var dismiss
    @State private var connectionPort = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let guid = store.pairing.pairedDeviceGUID {
                        Label("Paired", systemImage: "checkmark.circle.fill")
                            .font(.title2.bold()).foregroundStyle(Theme.accent)
                        handoff(guid: guid)
                    } else {
                        Text("On the Android device open Developer options, Wireless debugging, then Pair device with pairing code.")
                            .font(.subheadline).foregroundStyle(Theme.secondary)
                        ForEach(store.connection.discoveredDevices.filter { $0.pairingPort != nil }) { device in
                            if let port = device.pairingPort,
                               device.host != store.pairing.host || String(port) != store.pairing.port {
                                Button {
                                    store.send(.pairing(.prepare(host: device.host, port: port)))
                                } label: {
                                    HStack {
                                        Image(systemName: "link")
                                        Text(verbatim: WirelessDiscovery.address(device.host, port: port))
                                            .font(.subheadline.monospacedDigit())
                                        Spacer()
                                        Text("Use address").font(.subheadline.bold())
                                    }
                                    .padding(12)
                                    .background(Theme.raised, in: RoundedRectangle(cornerRadius: 12))
                                }
                                .disabled(store.pairing.isPairing)
                            }
                        }
                        Group {
                            labeledField("IP address or IP:port", text: hostBinding, keyboard: .asciiCapable)
                            labeledField("Pairing port", text: portBinding, keyboard: .numberPad)
                            labeledField("6-digit code", text: codeBinding, keyboard: .numberPad)
                                .privacySensitive()
                        }
                        .disabled(store.pairing.isPairing)
                        ErrorBanner(message: store.pairing.errorMessage)
                        PillButton(title: "Pair", systemImage: "link", isLoading: store.pairing.isPairing,
                                   disabled: !canPair, expands: true) { store.send(.pairing(.pair)) }
                    }
                }
                .padding(20)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(LabBackground().ignoresSafeArea())
            .navigationTitle("Pair device")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
        .tint(Theme.accent)
    }

    @ViewBuilder
    private func handoff(guid: String) -> some View {
        if !guid.isEmpty, let pairedAt = WirelessDiscovery.manualEndpoint(host: store.pairing.host, port: store.pairing.port) {
            let result = WirelessDiscovery.afterPairing(
                guid: guid, name: store.pairing.pairedDeviceName ?? "", pairedAt: pairedAt,
                connectionPort: connectionPort, nearby: store.connection.discoveredDevices
            )
            if case .identityConflict = result {
                ErrorBanner(message: "Another device is advertising at this address. Check the address on Android.")
            } else {
                let target = targetDevice(result)
                if let target, target.source == .bonjour {
                    Text(verbatim: WirelessDiscovery.address(target.host, port: target.port))
                        .font(.body.monospaced()).textSelection(.enabled)
                } else {
                    Text("Close the code dialog on Android. Enter the port next to this IP on the Wireless debugging screen.")
                        .font(.subheadline).foregroundStyle(Theme.secondary)
                    Text(verbatim: pairedAt.host).font(.body.monospaced()).textSelection(.enabled)
                    labeledField("Connection port", text: $connectionPort, keyboard: .numberPad)
                    if result == .pairingPort {
                        ErrorBanner(message: "This is a pairing port. Use the connection port from Wireless debugging.")
                    } else if result == .invalidPort {
                        ErrorBanner(message: "Enter a port from 1 to 65535.")
                    }
                }
                PillButton(title: "Connect", systemImage: "bolt.fill",
                           disabled: target == nil || store.connection.connectionState == .connecting, expands: true) {
                    guard let target else { return }
                    store.send(.connection(.connect(target)))
                    dismiss()
                }
            }
        } else {
            Text("Close the code dialog on Android. Use Nearby or enter the connection port in Saved.")
                .foregroundStyle(Theme.secondary)
        }
        PillButton(title: "Back to devices", systemImage: "chevron.backward", role: .secondary, expands: true) { dismiss() }
    }

    private func targetDevice(_ result: WirelessDiscovery.PairingHandoff) -> DiscoveredDevice? {
        if case .ready(let target) = result { return target }
        return nil
    }

    private var canPair: Bool {
        WirelessDiscovery.manualEndpoint(host: store.pairing.host, port: store.pairing.port) != nil
            && store.pairing.code.count == 6
    }

    private var hostBinding: Binding<String> {
        Binding(get: { store.pairing.host }, set: { store.send(.pairing(.setHost($0))) })
    }

    private var portBinding: Binding<String> {
        Binding(get: { store.pairing.port }, set: { store.send(.pairing(.setPort($0))) })
    }

    private var codeBinding: Binding<String> {
        Binding(get: { store.pairing.code }, set: { store.send(.pairing(.setCode($0))) })
    }

    private func labeledField(_ title: String, text: Binding<String>, keyboard: UIKeyboardType) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.ui)
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.tertiary)
            TextField(title.ui, text: text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(keyboard)
                .font(.title3.monospacedDigit())
                .foregroundStyle(Theme.cream)
                .padding(14)
                .background(Theme.panel, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Theme.line, lineWidth: 1)
                }
        }
    }
}
