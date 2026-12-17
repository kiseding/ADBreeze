import ComposableArchitecture
import ImageIO
import SwiftUI
import UIKit

struct ScreenshotsView: View {
    @Bindable var store: StoreOf<AppFeature>
    @State private var selected: ScreenshotEntry?
    @State private var confirmClear = false

    private let columns = [GridItem(.adaptive(minimum: 148, maximum: 220), spacing: 12)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                ErrorBanner(message: store.screenshots.errorMessage)
                HStack(spacing: 8) {
                    PillButton(
                        title: "Capture",
                        systemImage: "camera.viewfinder",
                        isLoading: store.screenshots.isCapturing || store.screenshots.isSaving,
                        disabled: !store.screenshots.isConnected || !store.screenshots.hasLoaded || store.screenshots.isBusy,
                        expands: true
                    ) {
                        store.send(.screenshots(.capture))
                    }
                    PillButton(title: "Clear", systemImage: "trash", role: .danger,
                               disabled: store.screenshots.entries.isEmpty || store.screenshots.isBusy) {
                        confirmClear = true
                    }
                }
                if store.screenshots.isLoading && store.screenshots.entries.isEmpty {
                    ProgressView("Loading gallery")
                        .tint(Theme.accent)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 24)
                } else if store.screenshots.entries.isEmpty {
                    LabEmpty(
                        symbol: "camera.viewfinder",
                        title: "No screenshots",
                        message: "Captures are pulled from the device and kept on this iPhone until you delete them."
                    )
                    .frame(minHeight: 280)
                } else {
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(store.screenshots.entries) { entry in
                            Button { selected = entry } label: {
                                thumbnail(entry)
                            }
                            .buttonStyle(.plain)
                            .disabled(store.screenshots.isBusy)
                        }
                    }
                }
            }
            .padding(16)
            .readableWidth(1040)
        }
        .navigationTitle("Shots")
        .labScreen()
        .connectionToolbar(store)
        .task {
            if !store.screenshots.hasLoaded { store.send(.screenshots(.load)) }
        }
        .refreshable { store.send(.screenshots(.load)) }
        .sheet(item: $selected) { entry in
            ScreenshotDetail(entry: entry) {
                store.send(.screenshots(.delete(entry.id)))
                selected = nil
            }
        }
        .confirmationDialog("Delete every saved screenshot?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear gallery", role: .destructive) { store.send(.screenshots(.clear)) }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func thumbnailTitle(_ entry: ScreenshotEntry) -> String {
        if let name = entry.deviceName, !name.isEmpty { return name }
        return "Android"
    }

    private func thumbnail(_ entry: ScreenshotEntry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                Theme.raised
                ScreenshotImage(entry: entry, thumbnail: true)
            }
            .frame(height: 210)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Theme.line, lineWidth: 1)
            }
            Text(thumbnailTitle(entry))
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.cream)
                .lineLimit(1)
            Text(entry.timestamp, style: .relative)
                .font(.caption2)
                .foregroundStyle(Theme.tertiary)
        }
    }
}

private struct ScreenshotDetail: View {
    let entry: ScreenshotEntry
    let onDelete: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                ScrollView {
                    ScreenshotImage(entry: entry, thumbnail: false)
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .padding(.horizontal, 16)
                }
                HStack {
                    Text("\(entry.metadata.pixelWidth)×\(entry.metadata.pixelHeight) · \(ByteCountFormatter.string(fromByteCount: Int64(entry.metadata.byteCount), countStyle: .file))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Theme.secondary)
                    Spacer()
                }
                .padding(.horizontal, 16)
            }
            .background(LabBackground().ignoresSafeArea())
            .navigationTitle(Text((entry.deviceName ?? "Screenshot").ui))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    ShareLink(item: entry.url, preview: SharePreview(Text((entry.deviceName ?? "Screenshot").ui))) {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
                ToolbarItem(placement: .destructiveAction) {
                    Button("Delete", systemImage: "trash", role: .destructive) { onDelete() }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

private struct ScreenshotImage: View {
    let entry: ScreenshotEntry
    let thumbnail: Bool
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: thumbnail ? .fill : .fit)
            } else {
                Image(systemName: "photo").foregroundStyle(Theme.tertiary)
            }
        }
        .task(id: entry.id) {
            let decoded = await ScreenshotDecoder.shared.image(for: entry, thumbnail: thumbnail)
            if !Task.isCancelled { image = decoded }
        }
        .onDisappear { image = nil }
    }
}

/// Serialize ImageIO work off the main actor to avoid parallel full-size decodes
/// when scrolling quickly. Only small previews are eligible for caching.
private actor ScreenshotDecoder {
    static let shared = ScreenshotDecoder()
    private let cache = NSCache<NSUUID, UIImage>()

    init() { cache.totalCostLimit = 16 * 1024 * 1024 }

    func image(for entry: ScreenshotEntry, thumbnail: Bool) -> UIImage? {
        guard !Task.isCancelled else { return nil }
        if thumbnail, let cached = cache.object(forKey: entry.id as NSUUID) { return cached }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(entry.url as CFURL, options) else { return nil }
        let decode: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: thumbnail ? 720 : 4096
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, decode as CFDictionary) else { return nil }
        let image = UIImage(cgImage: cg)
        if thumbnail {
            cache.setObject(image, forKey: entry.id as NSUUID, cost: cg.bytesPerRow * cg.height)
        }
        return image
    }
}
