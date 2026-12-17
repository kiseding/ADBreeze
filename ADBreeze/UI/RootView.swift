import ComposableArchitecture
import SwiftUI

enum WorkspaceSection: String, CaseIterable, Hashable, Identifiable {
    case devices
    case overview
    case apps
    case files
    case shell
    case logcat
    case screenshots

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .devices: "Devices"
        case .overview: "Device"
        case .apps: "Apps"
        case .files: "Files"
        case .shell: "Shell"
        case .logcat: "Logcat"
        case .screenshots: "Shots"
        }
    }

    var symbol: String {
        switch self {
        case .devices: "dot.radiowaves.left.and.right"
        case .overview: "iphone.gen3"
        case .apps: "square.grid.2x2.fill"
        case .files: "folder.fill"
        case .shell: "terminal.fill"
        case .logcat: "text.alignleft"
        case .screenshots: "camera.viewfinder"
        }
    }
}

private enum PhoneTab: String, CaseIterable, Hashable, Identifiable {
    case devices, apps, files, shell, more

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .devices: "Devices"
        case .apps: "Apps"
        case .files: "Files"
        case .shell: "Shell"
        case .more: "More"
        }
    }

    var symbol: String {
        switch self {
        case .devices: "dot.radiowaves.left.and.right"
        case .apps: "square.grid.2x2.fill"
        case .files: "folder.fill"
        case .shell: "terminal.fill"
        case .more: "square.grid.3x3.fill"
        }
    }
}

struct RootView: View {
    @Bindable var store: StoreOf<AppFeature>
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.scenePhase) private var scenePhase
    @State private var section: WorkspaceSection? = .devices
    @State private var phoneTab: PhoneTab = .devices

    var body: some View {
        Group {
            if sizeClass == .compact {
                compactLayout
            } else {
                regularLayout
            }
        }
        .preferredColorScheme(.dark)
        .tint(Theme.accent)
        .sensoryFeedback(.success, trigger: isConnected) { _, connected in connected }
        .task { store.send(.bootstrap) }
        .onChange(of: scenePhase) { previous, phase in
            if phase == .background { store.send(.connection(.setBackground(true))) }
            guard phase == .active else { return }
            if store.connection.discoverySuspended {
                store.send(.connection(.setBackground(false)))
            } else if previous == .inactive && (store.connection.localAccessDenied ||
                        (store.connection.discoveredDevices.isEmpty && !store.connection.isScanning)) {
                // Control Center and the first Local Network prompt may never
                // background the scene. Retry an empty or blocked discovery.
                store.send(.connection(.refreshDiscovery))
            }
        }
    }

    private var isConnected: Bool {
        store.connection.connectionState == .connected
    }

    private var regularLayout: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 232, ideal: 272, max: 320)
        } detail: {
            NavigationStack {
                sectionScreen(section ?? .devices)
            }
        }
        .navigationSplitViewStyle(.balanced)
        .background(LabBackground().ignoresSafeArea())
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 12) {
            AppBrandHeader()
                .padding(.horizontal, 18)
                .padding(.top, 12)

            ConnectionStrip(
                state: store.connection.connectionState,
                device: store.connection.connectingTo ?? store.connection.connectedDevice
            )
            .padding(.horizontal, 14)

            List(selection: $section) {
                Section("Connect") {
                    sidebarRow(.devices)
                }
                Section("Workspace") {
                    sidebarRow(.overview)
                    sidebarRow(.apps)
                    sidebarRow(.files)
                    sidebarRow(.shell)
                    sidebarRow(.logcat)
                    sidebarRow(.screenshots)
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
        }
        .background(LabBackground().ignoresSafeArea())
    }

    private func sidebarRow(_ item: WorkspaceSection) -> some View {
        Label(item.title, systemImage: item.symbol)
            .tag(item)
            .foregroundStyle(Theme.cream)
    }

    private var compactLayout: some View {
        TabView(selection: $phoneTab) {
            ForEach(PhoneTab.allCases) { tab in
                NavigationStack { phoneScreen(tab) }
                    .toolbarBackground(Theme.panel, for: .tabBar)
                    .toolbarBackground(.visible, for: .tabBar)
                    .tabItem { Label(tab.title, systemImage: tab.symbol) }
                    .tag(tab)
            }
        }
        .background(Theme.ink.ignoresSafeArea())
        .sensoryFeedback(.selection, trigger: phoneTab)
    }

    @ViewBuilder
    private func phoneScreen(_ tab: PhoneTab) -> some View {
        switch tab {
        case .devices:
            DevicesView(store: store)
        case .apps:
            AppsView(store: store)
        case .files:
            FilesView(store: store)
        case .shell:
            ShellView(store: store)
        case .more:
            MoreMenuView(store: store)
        }
    }

    @ViewBuilder
    private func sectionScreen(_ section: WorkspaceSection) -> some View {
        switch section {
        case .devices: DevicesView(store: store)
        case .overview: DeviceInfoView(store: store)
        case .apps: AppsView(store: store)
        case .files: FilesView(store: store)
        case .shell: ShellView(store: store)
        case .logcat: LogcatView(store: store)
        case .screenshots: ScreenshotsView(store: store)
        }
    }
}

private struct AppBrandHeader: View {
    private static let version = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
        .map { AppVersion.display($0) }

    var body: some View {
        HStack(spacing: 12) {
            Image("BrandIcon")
                .resizable()
                .frame(width: 48, height: 48)
                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: "ADBreeze")
                    .font(.system(.title2, design: .rounded, weight: .bold))
                    .foregroundStyle(Theme.cream)
                if let version = Self.version {
                    Text(verbatim: version)
                        .font(.subheadline.monospacedDigit().weight(.medium))
                        .foregroundStyle(Theme.accent)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private struct MoreMenuView: View {
    @Bindable var store: StoreOf<AppFeature>

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                AppBrandHeader()
                ConnectionStrip(
                    state: store.connection.connectionState,
                    device: store.connection.connectedDevice
                )
                menuLink(
                    title: "Device",
                    message: "Model, battery, build, and reboot",
                    symbol: WorkspaceSection.overview.symbol
                ) {
                    DeviceInfoView(store: store)
                }
                menuLink(
                    title: "Logcat",
                    message: "Live threadtime log with filters",
                    symbol: WorkspaceSection.logcat.symbol
                ) {
                    LogcatView(store: store)
                }
                menuLink(
                    title: "Screenshots",
                    message: "Capture the panel and keep a gallery",
                    symbol: WorkspaceSection.screenshots.symbol
                ) {
                    ScreenshotsView(store: store)
                }
            }
            .padding(16)
            .readableWidth()
        }
        .navigationTitle("More")
        .labScreen()
    }

    private func menuLink<Destination: View>(
        title: LocalizedStringKey,
        message: LocalizedStringKey,
        symbol: String,
        @ViewBuilder destination: () -> Destination
    ) -> some View {
        NavigationLink {
            destination()
        } label: {
            HStack(spacing: 14) {
                Image(systemName: symbol)
                    .font(.title3)
                    .foregroundStyle(Theme.accentInk)
                    .frame(width: 46, height: 46)
                    .background(Theme.accent, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.headline)
                        .foregroundStyle(Theme.cream)
                    Text(message)
                        .font(.subheadline)
                        .foregroundStyle(Theme.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.tertiary)
            }
            .padding(14)
            .background(Theme.panel, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(Theme.line, lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
    }
}

struct ConnectionToolbar: ViewModifier {
    @Bindable var store: StoreOf<AppFeature>

    func body(content: Content) -> some View {
        content.toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                switch store.connection.connectionState {
                case .connected:
                    Button("Disconnect", systemImage: "bolt.slash") {
                        store.send(.connection(.disconnect))
                    }
                    .tint(Theme.danger)
                case .connecting:
                    Button("Cancel") { store.send(.connection(.disconnect)) }
                case .disconnected, .error:
                    EmptyView()
                }
            }
        }
    }
}

extension View {
    func connectionToolbar(_ store: StoreOf<AppFeature>) -> some View {
        modifier(ConnectionToolbar(store: store))
    }
}

#Preview("Phone") {
    RootView(store: Store(initialState: AppFeature.State()) {
        AppFeature()
    })
}

#Preview("Phone · 中文") {
    RootView(store: Store(initialState: AppFeature.State()) {
        AppFeature()
    })
    .environment(\.locale, Locale(identifier: "zh-Hans"))
}
