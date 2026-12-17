import SwiftUI

enum Theme {
    static let ink = Color(red: 0.032, green: 0.058, blue: 0.090)
    static let panel = Color(red: 0.077, green: 0.116, blue: 0.169)
    static let raised = Color(red: 0.135, green: 0.190, blue: 0.255)
    static let line = Color.white.opacity(0.105)
    static let accent = Color(red: 0.290, green: 0.883, blue: 0.740)
    static let accentInk = Color(red: 0.014, green: 0.143, blue: 0.133)
    static let sky = Color(red: 0.455, green: 0.764, blue: 1)
    static let cream = Color(red: 0.948, green: 0.968, blue: 0.990)
    static let secondary = Color(red: 0.730, green: 0.787, blue: 0.852)
    static let tertiary = Color(red: 0.610, green: 0.679, blue: 0.755)
    static let danger = Color(red: 0.945, green: 0.435, blue: 0.404)
    static let warning = Color(red: 0.965, green: 0.745, blue: 0.365)
    static let info = Color(red: 0.490, green: 0.745, blue: 0.965)
}

struct LabBackground: View {
    var body: some View {
        LinearGradient(colors: [Theme.panel.opacity(0.6), Theme.ink], startPoint: .top, endPoint: .center)
            .background(Theme.ink)
    }
}

struct LabCard<Content: View>: View {
    var padding: CGFloat = 16
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.panel, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Theme.line, lineWidth: 1)
            }
    }
}

struct LabEmpty: View {
    let symbol: String
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(Theme.sky)
                .frame(width: 76, height: 76)
                .background(Theme.raised, in: Circle())
                .overlay { Circle().strokeBorder(Theme.line, lineWidth: 1) }
            Text(title.ui)
                .font(.title3.weight(.semibold))
                .foregroundStyle(Theme.cream)
            Text(message.ui)
                .font(.subheadline)
                .foregroundStyle(Theme.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct ErrorBanner: View {
    let message: String?

    var body: some View {
        if let message, !message.isEmpty {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(Theme.warning)
                    .padding(.top, 1)
                Text(message.ui)
                    .font(.footnote)
                    .foregroundStyle(Theme.cream)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .padding(12)
            .background(Theme.danger.opacity(0.16), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Theme.danger.opacity(0.38), lineWidth: 1)
            }
        }
    }
}

struct PillButton: View {
    enum Role { case primary, secondary, danger }

    let title: String
    var systemImage: String?
    var role: Role = .primary
    var isLoading = false
    var disabled = false
    var expands = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                        .tint(foreground)
                } else if let systemImage {
                    Image(systemName: systemImage)
                }
                Text(title.ui)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.center)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(foreground)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: expands ? .infinity : nil, minHeight: 44)
            .background(background, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .opacity(disabled && !isLoading ? 0.52 : 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isLoading || disabled)
    }

    private var background: Color {
        switch role {
        case .primary: Theme.accent
        case .secondary: Theme.raised
        case .danger: Theme.danger.opacity(0.18)
        }
    }

    private var foreground: Color {
        switch role {
        case .primary: Theme.accentInk
        case .secondary: Theme.cream
        case .danger: Theme.danger
        }
    }
}

struct ConnectionStrip: View {
    let state: ConnectionState
    let device: DiscoveredDevice?

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: state == .connected ? "checkmark.circle.fill" : "bolt.horizontal.circle")
                .foregroundStyle(color).font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text(title.ui)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.cream)
                Text(subtitle.ui)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Theme.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
            if state == .connecting {
                ProgressView().controlSize(.small).tint(Theme.accent)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(color.opacity(0.09), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Theme.line, lineWidth: 1)
        }
    }

    private var color: Color {
        switch state {
        case .connected: Theme.accent
        case .connecting: Theme.warning
        case .disconnected: Theme.tertiary
        case .error: Theme.danger
        }
    }

    private var title: String {
        switch state {
        case .connected: device?.name.isEmpty == false ? device?.name ?? "Connected" : "Connected"
        case .connecting: "Connecting"
        case .disconnected: "No device"
        case .error: "Connection failed"
        }
    }

    private var subtitle: String {
        switch state {
        case .connected:
            guard let device else { return "Wireless debugging session" }
            return WirelessDiscovery.address(device.host, port: device.port)
        case .connecting:
            if let device { return WirelessDiscovery.address(device.host, port: device.port) }
            return "Waiting for adbd"
        case .disconnected:
            return "Pair, then connect over Wi-Fi"
        case .error(let message):
            return message
        }
    }
}

extension String {
    /// Looks the English UI copy up in Localizable.strings.
    /// Device names, paths, and shell output stay as written when they are not keys.
    var ui: LocalizedStringKey { LocalizedStringKey(self) }
}

extension View {
    func labScreen() -> some View {
        background(LabBackground().ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbarBackground(Theme.ink, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
    }

    func readableWidth(_ maxWidth: CGFloat = 880) -> some View {
        frame(maxWidth: maxWidth)
            .frame(maxWidth: .infinity)
    }
}

func tailText(_ text: String, maxCharacters: Int) -> String {
    guard text.count > maxCharacters else { return text }
    let start = text.index(text.endIndex, offsetBy: -maxCharacters)
    return "…\n" + String(text[start...])
}

struct SharedFile: Identifiable {
    let id = UUID()
    let url: URL
}
