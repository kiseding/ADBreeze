import ComposableArchitecture
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    static let androidPackage = UTType(importedAs: "com.android.package-archive", conformingTo: .data)
}

struct AppsView: View {
    @Bindable var store: StoreOf<AppFeature>
    @State private var query = ""
    @State private var showSystem = false
    @State private var importAPK = false
    @State private var localError: String?
    @State private var pending: AppAction?

    var body: some View {
        let apps = visibleApps
        VStack(spacing: 0) {
            controls(count: apps.count)
            if apps.isEmpty {
                LabEmpty(
                    symbol: "square.grid.2x2",
                    title: store.apps.apps.isEmpty ? "No packages yet" : "Nothing matches",
                    message: isConnected
                        ? "Install an APK or pull to refresh the package list."
                        : "Connect a device to list, launch, and install packages."
                )
            } else {
                List {
                    ForEach(apps) { app in
                        VStack(alignment: .leading, spacing: 8) {
                            VStack(alignment: .leading, spacing: 3) {
                                if let name = app.displayName {
                                    Text(verbatim: name)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(Theme.cream)
                                        .lineLimit(1)
                                }
                                Text(verbatim: app.packageName)
                                    .font(app.displayName == nil ? .subheadline.monospaced() : .caption.monospaced())
                                    .foregroundStyle(app.displayName == nil ? Theme.cream : Theme.tertiary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .textSelection(.enabled)
                            }
                            HStack(spacing: 8) {
                                mini("Launch", "play.fill") { store.send(.apps(.launch(app.packageName))) }
                                mini("Stop", "stop.fill") { store.send(.apps(.forceStop(app.packageName))) }
                                mini("Clear", "eraser") { pending = AppAction(kind: .clear, package: app.packageName) }
                                mini("Remove", "trash", danger: true) {
                                    pending = AppAction(kind: .uninstall, package: app.packageName)
                                }
                            }
                            .disabled(!store.apps.canStartRequest)
                            .frame(maxWidth: .infinity)
                        }
                        .padding(.vertical, 6)
                        .listRowBackground(Theme.panel)
                        .listRowSeparatorTint(Theme.line)
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
        .navigationTitle("Apps")
        .labScreen()
        .connectionToolbar(store)
        .onChange(of: store.apps.isConnected) { _, connected in
            if !connected {
                pending = nil
                importAPK = false
                localError = nil
            }
        }
        .refreshable {
            // The ADB transport is serialized; a refresh queued behind an
            // upload would just spin until the transfer finished.
            guard store.apps.canStartRequest else { return }
            store.send(.apps(.load))
        }
        .fileImporter(isPresented: $importAPK, allowedContentTypes: apkTypes) { result in
            importPackage(result)
        }
        .confirmationDialog(
            Text((pending?.title ?? "Confirm").ui),
            isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
            titleVisibility: .visible,
            presenting: pending
        ) { action in
            Button(action.confirm.ui, role: .destructive) {
                switch action.kind {
                case .uninstall: store.send(.apps(.uninstall(action.package)))
                case .clear: store.send(.apps(.clearData(action.package)))
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { action in
            Text(action.package)
        }
    }

    private var isConnected: Bool { store.connection.connectionState == .connected }

    private func controls(count: Int) -> some View {
        VStack(spacing: 12) {
            ErrorBanner(message: localError ?? store.apps.errorMessage)
            if let progress = store.apps.installProgress {
                InstallProgressCard(progress: progress) {
                    store.send(.apps(.cancel))
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(Theme.tertiary)
                TextField("Filter app names and packages", text: $query)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .foregroundStyle(Theme.cream)
            }
            .padding(12)
            .background(Theme.panel, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Theme.line, lineWidth: 1)
            }
            VStack(spacing: 6) {
                HStack {
                    Toggle("System packages", isOn: $showSystem)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Theme.secondary)
                        .tint(Theme.accent)
                    Spacer()
                    Text("\(count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Theme.tertiary)
                }
                HStack {
                    // Nested state is read-only through `@Bindable`, so the
                    // toggle routes its writes back as an action.
                    Toggle(
                        "Grant runtime permissions",
                        isOn: Binding(
                            get: { store.apps.grantsPermissions },
                            set: { store.send(.apps(.setGrantsPermissions($0))) }
                        )
                    )
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.secondary)
                    .tint(Theme.accent)
                    Spacer()
                }
            }
            PillButton(
                title: "Install APK",
                systemImage: "square.and.arrow.down",
                isLoading: store.apps.isLoading,
                disabled: !store.apps.canStartRequest,
                expands: true
            ) {
                localError = nil
                importAPK = true
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 8)
        .animation(.snappy(duration: 0.28), value: store.apps.installProgress != nil)
    }

    private var visibleApps: [AppInfo] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let eligible = showSystem ? store.apps.apps : store.apps.apps.filter { app in
            let isSystem = app.packageName == "android"
                || app.packageName.hasPrefix("android.")
                || app.packageName.hasPrefix("com.android.")
            return !isSystem
        }
        guard !needle.isEmpty else { return eligible }
        return eligible.filter {
            $0.packageName.localizedCaseInsensitiveContains(needle)
                || $0.title.localizedCaseInsensitiveContains(needle)
        }
    }

    private func mini(_ title: String, _ symbol: String, danger: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .frame(width: 16)
                Text(title.ui)
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                    .fixedSize(horizontal: false, vertical: true)
            }
                .font(.caption.weight(.semibold))
                .foregroundStyle(danger ? Theme.danger : Theme.cream)
                .frame(maxWidth: .infinity, minHeight: 34)
                .padding(.horizontal, 5)
                .background(Theme.raised, in: Capsule())
        }
        .accessibilityLabel(title.ui)
        .buttonStyle(.plain)
    }

    private var apkTypes: [UTType] {
        [.androidPackage, .data]
    }

    private func importPackage(_ result: Result<URL, Error>) {
        switch result {
        case .failure(let error) where (error as? CocoaError)?.code == .userCancelled:
            // Dismissing the picker is not a failure worth a red banner.
            break
        case .failure(let error):
            localError = error.localizedDescription
        case .success(let url):
            guard url.pathExtension.lowercased() == "apk" else {
                localError = String(localized: "Choose an .apk file.")
                return
            }
            localError = nil
            store.send(.apps(.install(url)))
        }
    }
}

private struct AppAction: Identifiable {
    enum Kind { case uninstall, clear }
    let id = UUID()
    let kind: Kind
    let package: String

    var title: String {
        switch kind {
        case .uninstall: "Uninstall this package?"
        case .clear: "Clear app data?"
        }
    }

    var confirm: String {
        switch kind {
        case .uninstall: "Uninstall"
        case .clear: "Clear data"
        }
    }
}
