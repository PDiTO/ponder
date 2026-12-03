import AppKit
import SwiftUI

// Kakeibo design language adapted for macOS: neutral paper, crisp white/elevated sheets,
// one indigo accent for actions. Green, amber and red only describe live state.

enum Theme {
    // Surfaces — macOS-native dark tones (#141416 paper, #1F1F22 sheet) instead of stark iOS #000.
    static let paperNSColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0x14 / 255.0, green: 0x14 / 255.0, blue: 0x16 / 255.0, alpha: 1.0)
            : NSColor(srgbRed: 0xF2 / 255.0, green: 0xF2 / 255.0, blue: 0xF7 / 255.0, alpha: 1.0)
    }
    static let paper = Color(nsColor: paperNSColor)
    static let sheet = Color.adaptive(light: 0xFFFFFF, dark: 0x1F1F22)

    // Ink
    static let ink = Color.adaptive(light: 0x0B0B0F, dark: 0xF5F5F7)
    static let ink2 = Color.adaptive(light: 0x3C3C46, dark: 0xC7C7CF)
    static let ink3 = Color.adaptive(light: 0x5E5E69, dark: 0x9E9EA8)
    /// Decorative marks only (chevrons, arrows, empty-state icons); use `ink3` for readable text.
    static let ink4 = Color.adaptive(light: 0x9898A3, dark: 0x6E6E78)

    // Rules and fills
    static let rule = Color.adaptive(light: 0x3C3C43, dark: 0x545458, lightAlpha: 0.14, darkAlpha: 0.45)
    static let ruleStrong = Color.adaptive(light: 0x3C3C43, dark: 0x68686E, lightAlpha: 0.24, darkAlpha: 0.65)
    static let fill = Color.adaptive(light: 0x767680, dark: 0x8E8E93, lightAlpha: 0.11, darkAlpha: 0.22)
    static let fillHover = Color.adaptive(light: 0x767680, dark: 0x8E8E93, lightAlpha: 0.17, darkAlpha: 0.32)
    static let segThumb = Color.adaptive(light: 0xFFFFFF, dark: 0x48484D)

    // The one accent
    static let indigo = Color.adaptive(light: 0x2447D5, dark: 0x7F9BFF)
    static let indigoInk = Color.adaptive(light: 0xFFFFFF, dark: 0x0B0B0F)

    // Live status only
    static let gain = Color.adaptive(light: 0x12924F, dark: 0x3ECF7C)
    static let warn = Color.adaptive(light: 0xB56A00, dark: 0xF0A93B)
    static let loss = Color.adaptive(light: 0xD93A34, dark: 0xFF6A61)
    /// Higher-contrast red for 12-13 pt destructive text on tinted Light Mode fills (>= 4.5:1 AA).
    static let lossText = Color.adaptive(light: 0xB2221D, dark: 0xFF7B73)

    // Radii
    static let radiusSmall: CGFloat = 9
    static let radiusCard: CGFloat = 14
    static let radiusSidebar: CGFloat = 18

    /// Fonts: SF Pro Rounded for titles and figures, tabular digits everywhere.
    static func rounded(_ size: CGFloat, _ weight: Font.Weight = .bold) -> Font {
        .system(size: size, weight: weight, design: .rounded).monospacedDigit()
    }

    static func text(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight).monospacedDigit()
    }
}

extension Color {
    static func adaptive(
        light: UInt32,
        dark: UInt32,
        lightAlpha: Double = 1,
        darkAlpha: Double = 1
    ) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let hex = isDark ? dark : light
            let alpha = isDark ? darkAlpha : lightAlpha
            return NSColor(
                srgbRed: Double((hex >> 16) & 0xFF) / 255,
                green: Double((hex >> 8) & 0xFF) / 255,
                blue: Double(hex & 0xFF) / 255,
                alpha: alpha
            )
        })
    }
}

// MARK: - Live status tones & formatting

enum StatusTone {
    case good
    case caution
    case bad
    case idle

    var color: Color {
        switch self {
        case .good: return Theme.gain
        case .caution: return Theme.warn
        case .bad: return Theme.loss
        case .idle: return Theme.ink3
        }
    }

    static func forPing(_ ms: Int) -> StatusTone {
        if ms < 45 { return .good }
        if ms < 140 { return .caution }
        return .bad
    }

    static func forTotal(_ ms: Int) -> StatusTone {
        if ms < 250 { return .good }
        if ms < 600 { return .caution }
        return .bad
    }
}

enum LatencyFormat {
    static func multiplier(_ factor: Double?) -> String {
        guard let factor, factor.isFinite, factor > 0 else { return "–" }
        if factor >= 10 { return "\(Int(factor.rounded()))×" }
        return String(format: "%.1f×", factor)
    }

    static func seconds(fromMs ms: Int) -> String {
        String(format: "%.1f s", Double(max(0, ms)) / 1000)
    }

    /// Short host name for tight UI labels: "gpu-host.tailnet.ts.net" -> "gpu-host".
    static func shortHost(_ host: String) -> String {
        guard let first = host.split(separator: ".").first else { return host }
        if first.allSatisfy(\.isNumber) { return host }
        return String(first)
    }
}

// MARK: - Surfaces & dividers

struct SheetCard<Content: View>: View {
    var padding: CGFloat = 14
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .sheetSurface()
    }
}

extension View {
    func sheetSurface(radius: CGFloat = Theme.radiusCard) -> some View {
        background(Theme.sheet, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(Theme.rule, lineWidth: 0.5)
            )
    }

    /// Solid white/dark sheet with a thin semantic border so notice cards stay crisp.
    func accentSheetSurface(_ accent: Color, radius: CGFloat = Theme.radiusCard) -> some View {
        background(Theme.sheet, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(accent.opacity(0.38), lineWidth: 0.75)
            )
    }

    /// Borderless Kakeibo text field with subtle focus ring.
    func kakeiboField(focused: Bool = false) -> some View {
        textFieldStyle(.plain)
            .font(Theme.text(13))
            .foregroundStyle(Theme.ink)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Theme.fill, in: RoundedRectangle(cornerRadius: Theme.radiusSmall, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.radiusSmall, style: .continuous)
                    .strokeBorder(focused ? Theme.indigo : Color.clear, lineWidth: 1.5)
            )
    }
}

/// Small tinted icon container for notice cards and prominent headers.
struct IconTile: View {
    let symbol: String
    var tint: Color = Theme.indigo
    var size: CGFloat = 28

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.48, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: size * 0.28, style: .continuous))
    }
}

struct Hairline: View {
    var inset: CGFloat = 0

    var body: some View {
        Theme.rule
            .frame(height: 0.5)
            .padding(.leading, inset)
    }
}

/// Section caption above a card, matching Kakeibo's headings.
struct SectionCaption: View {
    let title: String
    var trailing: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(Theme.rounded(15, .bold))
                .foregroundStyle(Theme.ink)
            Spacer(minLength: 8)
            if let trailing {
                Text(trailing)
                    .font(Theme.text(12))
                    .foregroundStyle(Theme.ink3)
            }
        }
        .padding(.horizontal, 2)
        .padding(.bottom, 6)
    }
}

// MARK: - Dots, badges, pills

struct StatusDot: View {
    let tone: StatusTone
    var size: CGFloat = 8
    var pulsing: Bool = false

    var body: some View {
        if pulsing {
            PulsingDot(color: tone.color, size: size)
        } else {
            Circle()
                .fill(tone.color)
                .frame(width: size, height: size)
        }
    }
}

/// Pulsing dot whose layout box stays strictly `size × size` so adjacent text never shifts.
struct PulsingDot: View {
    let color: Color
    var size: CGFloat = 8
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if reduceMotion {
                Circle()
                    .fill(color)
                    .frame(width: size, height: size)
                    .background {
                        Circle()
                            .fill(color.opacity(0.24))
                            .frame(width: size * 1.6, height: size * 1.6)
                    }
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 24.0)) { context in
                    let t = context.date.timeIntervalSinceReferenceDate
                    let phase = (sin(t * 5) + 1) * 0.5
                    Circle()
                        .fill(color)
                        .frame(width: size, height: size)
                        .background {
                            Circle()
                                .fill(color.opacity(0.32 * (1 - phase)))
                                .frame(
                                    width: size * (1.2 + CGFloat(phase) * 0.9),
                                    height: size * (1.2 + CGFloat(phase) * 0.9)
                                )
                        }
                }
            }
        }
        .frame(width: size, height: size)
    }
}

struct Pill: View {
    let text: String
    var tone: StatusTone?
    var tint: Color?
    var symbol: String?

    var body: some View {
        HStack(spacing: 5) {
            if let tone {
                Circle().fill(tone.color).frame(width: 6, height: 6)
            }
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(tint ?? Theme.ink3)
            }
            Text(text)
                .font(Theme.text(11.5, .semibold))
                .foregroundStyle(tint ?? Theme.ink2)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(tint.map { $0.opacity(0.12) } ?? Theme.fill, in: Capsule())
        .fixedSize()
    }
}

struct LatencyPill: View {
    let entry: TranscriptEntry

    var body: some View {
        let tone = StatusTone.forTotal(entry.totalMs)
        HStack(spacing: 5) {
            Circle().fill(tone.color).frame(width: 6, height: 6)
            Text("\(entry.totalMs) ms")
                .font(Theme.text(11.5, .semibold))
                .foregroundStyle(Theme.ink)
            if let factor = entry.realtimeFactor {
                Text("· \(LatencyFormat.multiplier(factor))")
                    .font(Theme.text(11.5, .medium))
                    .foregroundStyle(Theme.ink3)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(Theme.fill, in: Capsule())
        .fixedSize()
    }
}

// MARK: - Buttons & Kakeibo menu picker

struct KakeiboButtonStyle: ButtonStyle {
    enum Role { case primary, secondary, quiet, danger }

    let role: Role
    var compact: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        KakeiboButtonBody(configuration: configuration, role: role, compact: compact)
    }
}

/// Inner View so `@Environment(\.isEnabled)` and `@State` hovering are installed by SwiftUI.
private struct KakeiboButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let role: KakeiboButtonStyle.Role
    let compact: Bool

    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    var body: some View {
        configuration.label
            .font(Theme.text(compact ? 12 : 13, .semibold))
            .foregroundStyle(foreground)
            .padding(.horizontal, compact ? 10 : 14)
            .padding(.vertical, compact ? 5.5 : 7)
            .background(background, in: RoundedRectangle(cornerRadius: Theme.radiusSmall, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: Theme.radiusSmall, style: .continuous))
            .opacity(configuration.isPressed ? 0.72 : 1)
            .onHover { hovering = $0 }
    }

    private var foreground: Color {
        if !isEnabled { return Theme.ink3.opacity(0.65) }
        switch role {
        case .primary: return Theme.indigoInk
        case .secondary: return Theme.indigo
        case .quiet: return hovering ? Theme.ink : Theme.ink2
        case .danger: return Theme.lossText
        }
    }

    private var background: Color {
        if !isEnabled {
            return role == .quiet ? .clear : Theme.fill
        }
        switch role {
        case .primary: return Theme.indigo.opacity(hovering ? 0.88 : 1)
        case .secondary: return hovering ? Theme.fillHover : Theme.fill
        case .quiet: return hovering ? Theme.fill : .clear
        case .danger: return Theme.loss.opacity(hovering ? 0.18 : 0.11)
        }
    }
}

extension ButtonStyle where Self == KakeiboButtonStyle {
    static func kakeibo(_ role: KakeiboButtonStyle.Role, compact: Bool = false) -> KakeiboButtonStyle {
        KakeiboButtonStyle(role: role, compact: compact)
    }
}

/// Kakeibo-styled dropdown menu replacing AppKit's system-blue `.pickerStyle(.menu)` badge.
struct KakeiboMenuPicker<Content: View>: View {
    let title: String
    var maxWidth: CGFloat? = .infinity
    @ViewBuilder let menuContent: () -> Content
    @State private var hovering = false

    var body: some View {
        Menu {
            menuContent()
        } label: {
            HStack(spacing: 6) {
                Text(title)
                    .font(Theme.text(12.5, .medium))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if maxWidth != nil {
                    Spacer(minLength: 4)
                }
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.ink3)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: maxWidth, alignment: .leading)
            .background(hovering ? Theme.fillHover : Theme.fill, in: RoundedRectangle(cornerRadius: Theme.radiusSmall, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: Theme.radiusSmall, style: .continuous))
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

/// Shared subtle trash icon button with consistent destructive hover styling.
struct TrashIconButton: View {
    let help: String
    let accessibilityLabel: String
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "trash")
                .font(.system(size: 11.5))
                .foregroundStyle(hovering ? Theme.lossText : Theme.ink3)
                .frame(width: 26, height: 26)
                .background(
                    hovering ? Theme.loss.opacity(0.10) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(accessibilityLabel)
    }
}

struct IconCircleButton: View {
    let symbol: String
    let help: String
    var spinning: Bool = false
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            ZStack {
                if spinning {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: symbol)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(hovering ? Theme.ink : Theme.ink2)
                }
            }
            .frame(width: 26, height: 26)
            .background(hovering ? Theme.fillHover : Theme.fill, in: Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

// MARK: - Shared Ponder controls

/// Segmented Network / Local switcher shared by the menu bar popover and Settings.
struct ModeSwitcher: View {
    @ObservedObject var app: AppController

    var body: some View {
        HStack(spacing: 2) {
            ForEach(BackendMode.allCases) { mode in
                let active = app.backendMode == mode
                let needsDownload = mode == .local && !app.localModels.isInstalled
                Button {
                    app.requestMode(mode)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: mode.symbolName)
                            .font(.system(size: 11.5, weight: .semibold))
                        Text(mode.shortLabel)
                            .font(Theme.text(12.5, active ? .semibold : .medium))
                        if needsDownload {
                            Image(systemName: "arrow.down.circle")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(Theme.ink3)
                        }
                    }
                    .foregroundStyle(active ? Theme.ink : Theme.ink3)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .background {
                        if active {
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Theme.segThumb)
                                .shadow(color: .black.opacity(0.10), radius: 1.5, y: 1)
                        }
                    }
                    .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Theme.fill, in: RoundedRectangle(cornerRadius: Theme.radiusSmall, style: .continuous))
    }
}

/// Segmented Off / Fast switcher for post-ASR text cleanup (ready for a future Smart segment).
struct CleanupSwitcher: View {
    @ObservedObject var app: AppController

    var body: some View {
        HStack(spacing: 2) {
            ForEach(CleanupMode.allCases) { mode in
                let active = app.cleanupMode == mode
                Button {
                    app.cleanupMode = mode
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: mode.symbolName)
                            .font(.system(size: 11.5, weight: .semibold))
                        Text(mode.shortLabel)
                            .font(Theme.text(12.5, active ? .semibold : .medium))
                    }
                    .foregroundStyle(active ? Theme.ink : Theme.ink3)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .background {
                        if active {
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Theme.segThumb)
                                .shadow(color: .black.opacity(0.10), radius: 1.5, y: 1)
                        }
                    }
                    .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Theme.fill, in: RoundedRectangle(cornerRadius: Theme.radiusSmall, style: .continuous))
    }
}

/// Inline prompt shown when the user picks Local before the Core ML model is installed.
struct LocalDownloadPrompt: View {
    @ObservedObject var app: AppController

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 9) {
                IconTile(symbol: "arrow.down.circle.fill", tint: Theme.indigo, size: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Local model not installed")
                        .font(Theme.text(12.5, .semibold))
                        .foregroundStyle(Theme.ink)
                    Text(
                        app.localModels.isDownloading
                            ? app.localModels.downloadStatus
                            : "Parakeet TDT v3 Core ML (~600 MB). Stays at 0 MB RAM until you use it."
                    )
                    .font(Theme.text(11.5))
                    .foregroundStyle(Theme.ink3)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let err = app.localModels.lastError, !app.localModels.isDownloading {
                Text(err)
                    .font(Theme.text(11.5))
                    .foregroundStyle(Theme.loss)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                if app.localModels.isDownloading {
                    ProgressView().controlSize(.small)
                    Text(app.switchToLocalWhenInstalled ? "Switches to Local when ready" : "Downloading in background…")
                        .font(Theme.text(11.5))
                        .foregroundStyle(Theme.ink3)
                } else {
                    Button("Download & switch") {
                        app.downloadLocalModel(switchWhenReady: true)
                    }
                    .buttonStyle(.kakeibo(.primary, compact: true))
                }
                Spacer()
                Button("Not now") { app.dismissLocalDownloadPrompt() }
                    .buttonStyle(.kakeibo(.quiet, compact: true))
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accentSheetSurface(Theme.indigo)
    }
}

/// Crisp solid-sheet notice for missing Accessibility or Microphone access.
struct PermissionsBanner: View {
    @ObservedObject var app: AppController

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !app.accessibilityGranted {
                row(
                    symbol: "keyboard",
                    title: "Accessibility",
                    detail: "Global hotkey & paste",
                    accessibilityLabel: "Grant Accessibility permission"
                ) {
                    app.openAccessibilitySettings()
                }
            }
            if !app.accessibilityGranted && !app.microphoneGranted {
                Hairline()
            }
            if !app.microphoneGranted {
                row(
                    symbol: "mic.slash",
                    title: "Microphone",
                    detail: "Capture your speech",
                    accessibilityLabel: "Grant Microphone permission"
                ) {
                    app.openMicrophoneSettings()
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accentSheetSurface(Theme.warn)
    }

    private func row(
        symbol: String,
        title: String,
        detail: String,
        accessibilityLabel: String,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 10) {
            IconTile(symbol: symbol, tint: Theme.warn, size: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(Theme.text(12.5, .semibold))
                    .foregroundStyle(Theme.ink)
                Text(detail)
                    .font(Theme.text(11.5))
                    .foregroundStyle(Theme.ink3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .layoutPriority(1)
            Spacer(minLength: 6)
            Button("Grant", action: action)
                .buttonStyle(.kakeibo(.primary, compact: true))
                .fixedSize()
                .accessibilityLabel(accessibilityLabel)
        }
    }
}

// MARK: - Latency chart

/// Recent dictations as stacked bars, oldest on the left: solid indigo is
/// inference, the pale cap is network and overhead.
struct LatencyBarChart: View {
    let entries: [TranscriptEntry]
    var height: CGFloat = 64
    var maxBars = 30

    var body: some View {
        let shown = Array(entries.prefix(maxBars).reversed())
        let peak = max(shown.map(\.totalMs).max() ?? 1, 1)

        HStack(alignment: .bottom, spacing: 3) {
            ForEach(shown) { entry in
                let total = max(2, CGFloat(entry.totalMs) / CGFloat(peak) * height)
                let rawInfer = CGFloat(entry.inferMs) / CGFloat(peak) * height
                let inferH = min(total, max(2, rawInfer))
                let otherH = max(0, total - inferH)
                let otherMs = max(0, entry.totalMs - entry.inferMs)
                VStack(spacing: 0) {
                    if otherH > 0 {
                        Theme.indigo.opacity(0.28)
                            .frame(height: otherH)
                    }
                    Theme.indigo
                        .frame(height: inferH)
                }
                .clipShape(RoundedRectangle(cornerRadius: 2.5, style: .continuous))
                .frame(maxWidth: .infinity)
                .help("\(entry.totalMs) ms total (\(entry.inferMs) ms \(entry.engineLabel), \(otherMs) ms other)")
            }
            if shown.count < maxBars {
                ForEach(0..<(maxBars - shown.count), id: \.self) { _ in
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(Theme.fill)
                        .frame(maxWidth: .infinity)
                        .frame(height: 2)
                }
            }
        }
        .frame(height: height, alignment: .bottom)
    }
}

struct ChartLegend: View {
    var body: some View {
        HStack(spacing: 10) {
            swatch(Theme.indigo, label: "Inference")
            swatch(Theme.indigo.opacity(0.28), label: "Other time")
        }
    }

    private func swatch(_ color: Color, label: String) -> some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(color)
                .frame(width: 8, height: 8)
            Text(label)
                .font(Theme.text(11))
                .foregroundStyle(Theme.ink3)
        }
    }
}

// MARK: - Wrapping chip layout

struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        let childProposal = ProposedViewSize(width: maxWidth.isFinite ? maxWidth : nil, height: nil)
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(childProposal)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += rowHeight + lineSpacing
                rowHeight = 0
            }
            x += size.width + spacing
            usedWidth = max(usedWidth, x - spacing)
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: maxWidth.isFinite ? maxWidth : usedWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let childProposal = ProposedViewSize(width: bounds.width, height: nil)
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(childProposal)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + lineSpacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
