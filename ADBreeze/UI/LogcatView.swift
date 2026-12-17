import ComposableArchitecture
import SwiftUI
import UIKit
import UniformTypeIdentifiers

private struct LogDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.plainText] }
    let snapshot: LogcatSnapshot

    init(rows: [LogEntry]) { snapshot = LogcatSnapshot(rows: rows) }
    init(configuration: ReadConfiguration) throws { throw CocoaError(.fileReadUnsupportedScheme) }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: snapshot.encoded())
    }
}

struct LogcatView: View {
    @Bindable var store: StoreOf<AppFeature>
    @State private var filter = LogcatFilter()
    @State private var follow = true
    @State private var document: LogDocument?
    @State private var exporting = false
    @State private var exportError: String?

    var body: some View {
        let visibleEntries = store.logcat.buffer.visible
        VStack(spacing: 0) {
            controls(count: visibleEntries.count)
            if store.logcat.buffer.hasTrimmed {
                Text("Older lines removed · 5,000 lines or 8 MiB of text")
                    .font(.caption).foregroundStyle(Theme.secondary)
            }
            if visibleEntries.isEmpty {
                LabEmpty(
                    symbol: "text.alignleft",
                    title: store.logcat.buffer.entries.isEmpty ? "Log is quiet" : "Filter hid every line",
                    message: !store.logcat.buffer.entries.isEmpty ? "Reset filters to see all retained lines." : store.logcat.isCapturing
                        ? "Lines show up as logcat writes them. Threadtime format is parsed into level, tag, and message."
                        : "Start capture after the device is connected."
                )
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(visibleEntries) { entry in
                                logRow(entry)
                                    .id(entry.id)
                            }
                        }
                        .padding(.vertical, 6)
                    }
                    .onChange(of: follow ? visibleEntries.last?.id : nil, initial: true) { _, id in
                        if let id { proxy.scrollTo(id, anchor: .bottom) }
                    }
                }
            }
        }
        .navigationTitle("Logcat")
        .onAppear { filter = store.logcat.buffer.filter }
        .onChange(of: store.logcat.isConnected) { _, connected in
            if connected {
                filter = store.logcat.buffer.filter
                exportError = nil
            }
        }
        .onChange(of: filter) { _, value in store.send(.logcat(.setFilter(value))) }
        .fileExporter(isPresented: $exporting, document: document, contentType: .plainText,
                      defaultFilename: "ADBreeze-Logcat") { result in
            document = nil
            if case .failure(let error) = result { exportError = error.localizedDescription }
        }
        .onChange(of: exporting) { _, active in if !active { document = nil } }
        .labScreen()
        .connectionToolbar(store)
    }

    private func controls(count: Int) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ErrorBanner(message: store.logcat.errorMessage ?? exportError)
            HStack(spacing: 8) {
                PillButton(
                    title: store.logcat.isCapturing ? "Stop" : "Start",
                    systemImage: store.logcat.isCapturing ? "stop.fill" : "play.fill",
                    role: store.logcat.isCapturing ? .danger : .primary,
                    disabled: !store.logcat.isConnected && !store.logcat.isCapturing
                ) {
                    store.send(store.logcat.isCapturing ? .logcat(.stop) : .logcat(.start))
                }
                PillButton(title: "Clear", systemImage: "trash", role: .secondary, disabled: store.logcat.buffer.entries.isEmpty) {
                    store.send(.logcat(.clear))
                }
                Spacer()
                Button {
                    follow.toggle()
                } label: {
                    Label((follow ? "Follow" : "Follow paused").ui, systemImage: follow ? "arrow.down.to.line" : "pause")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(follow ? Theme.accent : Theme.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityHint(Text("Toggle auto-scroll without stopping capture."))
            }
            HStack(spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        levelButtons
                    }
                }
                Menu {
                    Button("Errors and crashes", systemImage: "exclamationmark.triangle") {
                        filter.levels = [.error, .fatal]
                    }
                    Button("Warnings and above") { filter.levels = [.warning, .error, .fatal] }
                    Button("Reset filters", systemImage: "arrow.counterclockwise") { filter = LogcatFilter() }
                    Divider()
                    Button("Export filtered log (.txt)", systemImage: "square.and.arrow.up") {
                        exportError = nil
                        document = LogDocument(rows: store.logcat.buffer.visible)
                        exporting = true
                    }
                    .disabled(count == 0 || exporting)
                } label: {
                    Image(systemName: "ellipsis.circle").font(.title3).frame(width: 44, height: 44)
                }
                .accessibilityLabel("Filters and export")
            }
            if filter.processID != nil || filter.exactTag != nil {
                HStack {
                    if let pid = filter.processID {
                        Button { filter.processID = nil } label: { Label("PID \(pid)", systemImage: "xmark.circle.fill") }
                    }
                    if let tag = filter.exactTag {
                        Button { filter.exactTag = nil } label: { Label(tag, systemImage: "xmark.circle.fill") }
                    }
                }
                .font(.caption).lineLimit(1).tint(Theme.sky)
            }
            searchField(count: count)
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }

    private var levelButtons: some View {
        ForEach(LogEntry.LogLevel.allCases, id: \.self) { level in
            let on = filter.levels.contains(level)
            Button(level.rawValue) {
                if on { filter.levels.remove(level) } else { filter.levels.insert(level) }
            }
            .font(.caption.weight(.bold).monospaced())
            .foregroundStyle(on ? Theme.accentInk : levelColor(level))
            .frame(width: 28, height: 28)
            .background(on ? levelColor(level) : Theme.panel, in: Circle())
            .accessibilityAddTraits(on ? .isSelected : [])
        }
    }

    private func searchField(count: Int) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(Theme.tertiary)
            TextField("Filter by tag, message or PID", text: $filter.query)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .foregroundStyle(Theme.cream)
            if filter != LogcatFilter() {
                Button("Reset filters", systemImage: "xmark.circle.fill") { filter = LogcatFilter() }
                    .labelStyle(.iconOnly).tint(Theme.secondary)
            }
            Text("\(count)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(Theme.tertiary)
        }
        .padding(10)
        .background(Theme.panel, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func logRow(_ entry: LogEntry) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(entry.level.rawValue)
                .font(.caption2.weight(.black).monospaced())
                .foregroundStyle(Theme.accentInk)
                .frame(width: 18, height: 18)
                .background(levelColor(entry.level), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(entry.tag.isEmpty ? String(localized: "log") : entry.tag)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.sky)
                        .lineLimit(1)
                    if !entry.pid.isEmpty {
                        Text(verbatim: "PID \(entry.pid)").font(.caption2.monospacedDigit()).foregroundStyle(Theme.secondary)
                    }
                    Text(entry.timestamp)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(Theme.tertiary)
                        .lineLimit(1)
                }
                Text(entry.message.isEmpty ? " " : entry.message)
                    .font(.caption.monospaced())
                    .foregroundStyle(Theme.cream)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .contextMenu {
            if !entry.pid.isEmpty {
                Button("Filter this process", systemImage: "cpu") { filter.processID = entry.pid }
            }
            if !entry.tag.isEmpty {
                Button("Filter this tag", systemImage: "tag") { filter.exactTag = entry.tag }
            }
            Button("Copy line", systemImage: "doc.on.doc") { UIPasteboard.general.string = entry.logLine }
        }
    }

    private func levelColor(_ level: LogEntry.LogLevel) -> Color {
        switch level {
        case .verbose, .silent, .unknown: Theme.tertiary
        case .debug: Theme.info
        case .info: Theme.accent
        case .warning: Theme.warning
        case .error, .fatal: Theme.danger
        }
    }
}
