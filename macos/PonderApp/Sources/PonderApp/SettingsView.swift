import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum SettingsSection: String, CaseIterable, Identifiable {
    case engine
    case audio
    case vocabulary
    case history
    case general

    var id: String { rawValue }

    var title: String {
        switch self {
        case .engine: return "Engine"
        case .audio: return "Audio & Hotkey"
        case .vocabulary: return "Vocabulary"
        case .history: return "History"
        case .general: return "General"
        }
    }

    var subtitle: String {
        switch self {
        case .engine: return "Where speech becomes text, and how fast."
        case .audio: return "The key you hold and the mic it listens to."
        case .vocabulary: return "Words and fixes shared with every Mac."
        case .history: return "Kept for 7 days. Click one to copy."
        case .general: return "How Ponder starts and signals you."
        }
    }

    var symbol: String {
        switch self {
        case .engine: return "bolt.horizontal"
        case .audio: return "mic"
        case .vocabulary: return "character.book.closed"
        case .history: return "clock"
        case .general: return "gearshape"
        }
    }
}

/// Paper canvas, a floating sheet sidebar, and sheet cards for content.
///
/// The window has no `.fullSizeContentView`, so this view starts below the native
/// (transparent, paper-coloured) title bar and can never draw over the traffic lights.
struct SettingsView: View {
    @ObservedObject var app: AppController
    @State private var section: SettingsSection = .engine

    var body: some View {
        ZStack {
            Theme.paper

            HStack(alignment: .top, spacing: 0) {
                SettingsSidebar(app: app, section: $section)
                    .frame(width: 184)
                    .padding(.leading, 12)
                    .padding(.bottom, 12)

                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        pageHeader

                        switch section {
                        case .engine: EnginePage(app: app)
                        case .audio: AudioPage(app: app)
                        case .vocabulary: VocabularyPage(app: app)
                        case .history: HistoryPage(app: app)
                        case .general: GeneralPage(app: app)
                        }
                    }
                    .padding(.top, 2)
                    .padding(.leading, 20)
                    .padding(.trailing, 22)
                    .padding(.bottom, 24)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .id(section)
                .clipped()
                .modifier(FileDropTarget(enabled: section == .history, app: app))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(minWidth: 700, idealWidth: 740, minHeight: 520, idealHeight: 560)
        .onAppear {
            app.refreshPermissions(prompt: false)
            app.refreshLaunchAtLogin()
            app.refreshAudioDevices()
        }
    }

    private var pageHeader: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .center, spacing: 10) {
                Text(section.title)
                    .font(Theme.rounded(26, .bold))
                    .foregroundStyle(Theme.ink)
                Spacer(minLength: 8)
                if section == .vocabulary {
                    VocabSyncPill(app: app)
                }
                if section == .history {
                    TranscribeFileButton(app: app)
                }
            }
            Text(section.subtitle)
                .font(Theme.text(13))
                .foregroundStyle(Theme.ink3)
        }
        .padding(.horizontal, 2)
    }
}

// MARK: - Sidebar

private struct SettingsSidebar: View {
    @ObservedObject var app: AppController
    @Binding var section: SettingsSection

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text("Ponder")
                    .font(Theme.rounded(21, .bold))
                    .foregroundStyle(Theme.ink)
                Text("SETTINGS")
                    .font(.system(size: 9.5, weight: .semibold))
                    .tracking(1.4)
                    .foregroundStyle(Theme.ink3)
            }
            .padding(.horizontal, 10)
            .padding(.top, 12)
            .padding(.bottom, 12)

            ForEach(SettingsSection.allCases) { item in
                SidebarRow(item: item, selected: section == item) {
                    section = item
                }
            }

            Spacer()

            sidebarStatus

            SidebarVersions(app: app)
                .padding(.horizontal, 10)
                .padding(.top, 8)
        }
        .padding(.horizontal, 8)
        .padding(.bottom, 10)
        .frame(maxHeight: .infinity, alignment: .top)
        .sheetSurface(radius: Theme.radiusSidebar)
    }

    /// Name and ping on top, state underneath. Each fact appears once.
    private var sidebarStatus: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 7) {
                StatusDot(tone: app.statusTone, size: 7, pulsing: app.isRecording)
                Text(sidebarTitle)
                    .font(Theme.text(12, .semibold))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if let ping = app.endpointStatus.pingMs, app.backendMode == .network {
                    Text("\(ping) ms")
                        .font(Theme.text(11.5, .medium))
                        .foregroundStyle(Theme.ink3)
                }
            }
            Text(sidebarDetail)
                .font(Theme.text(11))
                .foregroundStyle(Theme.ink3)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 14)
        }
        .padding(10)
        .background(Theme.fill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var sidebarTitle: String {
        switch app.backendMode {
        case .network: return app.shortServerHost
        case .local: return "This Mac"
        }
    }

    private var sidebarDetail: String {
        if app.isRecording { return "Listening…" }
        if app.isTranscribing { return "Transcribing…" }
        switch app.backendMode {
        case .network:
            switch app.endpointStatus {
            case .connected: return "Connected · GPU"
            case .checking: return "Checking…"
            case .unknown: return "Not tested yet"
            case .error:
                return (app.autoFallbackToLocal && app.localModels.isInstalled)
                    ? "Offline · Local fallback ready"
                    : "Unreachable"
            }
        case .local:
            return app.localModels.isInstalled ? "Local · Core ML" : "Local model not installed"
        }
    }
}

/// "Ponder 0.3.1" and, in Network mode with a /health response in hand, "Server 0.3.1".
/// A server older than the app is flagged so it gets updated.
private struct SidebarVersions: View {
    @ObservedObject var app: AppController

    /// Fits "Ponder" and "Server" at 10.5 pt, so the values line up in a second column.
    private let labelWidth: CGFloat = 42
    /// The last version the server reported, shown while a health check is running so the line
    /// does not vanish and shift the sidebar on every re-check.
    @State private var lastServerVersion: String?

    /// Nil in Local mode and when the server is unreachable or not yet checked.
    private var serverVersion: String? {
        guard app.backendMode == .network else { return nil }
        switch app.endpointStatus {
        case .connected(let health, _): return health.version
        case .checking: return lastServerVersion
        case .unknown, .error: return nil
        }
    }

    var body: some View {
        let appVersion = AppVersion.current
        VStack(alignment: .leading, spacing: 3) {
            row("Ponder", Text(appVersion.displayValue).foregroundStyle(Theme.ink3))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(appVersion.accessibilityLabel)

            if let server = serverVersion {
                if VersionNumber.isServer(server, olderThan: appVersion.short) {
                    row("Server", Text("\(server) · older").fontWeight(.semibold).foregroundStyle(Theme.warn))
                        .help("The server is older than this app and should be updated.")
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Server version \(server), older than this app")
                } else {
                    row("Server", Text(server).foregroundStyle(Theme.ink3))
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Server version \(server)")
                }
            }
        }
        .font(Theme.text(10.5))
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { lastServerVersion = app.endpointStatus.health?.version }
        .onChange(of: app.endpointStatus) { _, status in
            if let version = status.health?.version {
                lastServerVersion = version
            } else if status != .checking {
                lastServerVersion = nil
            }
        }
    }

    private func row(_ label: String, _ value: Text) -> some View {
        HStack(spacing: 0) {
            Text(label)
                .foregroundStyle(Theme.ink4)
                .frame(width: labelWidth, alignment: .leading)
            value
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}

private struct SidebarRow: View {
    let item: SettingsSection
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: item.symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 18)
                Text(item.title)
                    .font(Theme.text(13, selected ? .semibold : .medium))
                Spacer()
            }
            .foregroundStyle(selected ? Theme.indigo : Theme.ink)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                rowBackground,
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var rowBackground: Color {
        if selected { return Theme.fill }
        if hovering { return Theme.fill.opacity(0.55) }
        return .clear
    }
}

// MARK: - Shared rows

/// A label on the left, a control on the right, like a Kakeibo ledger row.
private struct SettingRow<Trailing: View>: View {
    let title: String
    var detail: String?
    var symbol: String?
    var verticalPadding: CGFloat = 10
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 12) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.indigo)
                    .frame(width: 20)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(Theme.text(13, .semibold))
                    .foregroundStyle(Theme.ink)
                if let detail {
                    Text(detail)
                        .font(Theme.text(11.5))
                        .foregroundStyle(Theme.ink3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .layoutPriority(1)
            Spacer(minLength: 10)
            trailing
        }
        .padding(.vertical, verticalPadding)
    }
}

private struct ToggleRow: View {
    let title: String
    var detail: String?
    var verticalPadding: CGFloat = 10
    @Binding var isOn: Bool

    var body: some View {
        SettingRow(title: title, detail: detail, verticalPadding: verticalPadding) {
            Toggle(title, isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(Theme.indigo)
        }
    }
}

private struct StatBlock: View {
    let label: String
    let value: String
    var unit: String?
    var tone: StatusTone?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                if let tone {
                    Circle().fill(tone.color).frame(width: 6, height: 6)
                }
                Text(label)
                    .font(Theme.text(11.5))
                    .foregroundStyle(Theme.ink3)
                    .lineLimit(1)
            }
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value)
                    .font(Theme.rounded(19, .bold))
                    .foregroundStyle(Theme.ink)
                if let unit {
                    Text(unit)
                        .font(Theme.text(11.5, .medium))
                        .foregroundStyle(Theme.ink3)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private func medianDouble(_ values: [Double]) -> Double? {
    guard !values.isEmpty else { return nil }
    let sorted = values.sorted()
    let mid = sorted.count / 2
    return sorted.count.isMultiple(of: 2) ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
}

private func median(_ values: [Int]) -> Int? {
    guard !values.isEmpty else { return nil }
    let sorted = values.sorted()
    let mid = sorted.count / 2
    return sorted.count.isMultiple(of: 2) ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
}

// MARK: - Engine

private struct EnginePage: View {
    @ObservedObject var app: AppController
    @FocusState private var endpointFocused: Bool

    private var fallbackBinding: Binding<Bool> {
        Binding(
            get: { app.localModels.isInstalled && app.autoFallbackToLocal },
            set: { app.autoFallbackToLocal = $0 }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if !app.accessibilityGranted || !app.microphoneGranted {
                PermissionsBanner(app: app)
            }

            LatencyHeroCard(app: app)

            VStack(alignment: .leading, spacing: 0) {
                SectionCaption(title: "Transcription engine")
                SheetCard {
                    VStack(alignment: .leading, spacing: 12) {
                        ModeSwitcher(app: app)
                        if app.showLocalDownloadPrompt && !app.localModels.isInstalled {
                            LocalDownloadPrompt(app: app)
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            Text("Tailscale endpoint")
                                .font(Theme.text(12, .medium))
                                .foregroundStyle(Theme.ink3)
                            HStack(spacing: 8) {
                                TextField(
                                    "Server Endpoint",
                                    text: $app.serverURL,
                                    prompt: Text(AppController.serverURLPlaceholder)
                                )
                                .focused($endpointFocused)
                                .kakeiboField(focused: endpointFocused)
                                .onSubmit { Task { await app.testEndpointAndSync() } }
                                Button("Test") { Task { await app.testEndpointAndSync() } }
                                    .buttonStyle(.kakeibo(.primary))
                                    .fixedSize()
                            }
                            healthRow
                            if let idle = app.endpointStatus.health?.idle_minutes {
                                Text(
                                    idle > 0
                                        ? "Server frees GPU memory after \(idle) min without dictation and reloads it when you start speaking."
                                        : "Server keeps the model in GPU memory."
                                )
                                .font(Theme.text(11))
                                .foregroundStyle(Theme.ink3)
                                .fixedSize(horizontal: false, vertical: true)
                            }
                        }

                        Hairline()

                        ToggleRow(
                            title: "Auto-fallback to Local",
                            detail: app.localModels.isInstalled
                                ? "Use Core ML on this Mac if the server can't be reached."
                                : "Install the Local model below to enable this.",
                            verticalPadding: 2,
                            isOn: fallbackBinding
                        )
                        .disabled(!app.localModels.isInstalled)
                    }
                }
            }
            .animation(.easeOut(duration: 0.18), value: app.showLocalDownloadPrompt)

            VStack(alignment: .leading, spacing: 0) {
                SectionCaption(title: "Text cleanup")
                SheetCard {
                    VStack(alignment: .leading, spacing: 10) {
                        CleanupSwitcher(app: app)
                        Text(app.cleanupMode.detail)
                            .font(Theme.text(12))
                            .foregroundStyle(Theme.ink3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 0) {
                SectionCaption(title: "Local model", trailing: "Optional")
                LocalModelCard(app: app)
            }
        }
    }

    @ViewBuilder
    private var healthRow: some View {
        HStack(spacing: 7) {
            switch app.endpointStatus {
            case .unknown:
                StatusDot(tone: .idle, size: 7)
                Text("Not tested yet")
                    .foregroundStyle(Theme.ink3)
            case .checking:
                ProgressView().controlSize(.mini)
                Text("Checking /health…")
                    .foregroundStyle(Theme.ink3)
            case .connected(let health, let ping):
                StatusDot(tone: .good, size: 7)
                Text("\(health.host) · \(health.engine) · \(health.model)")
                    .foregroundStyle(Theme.ink2)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 6)
                Pill(text: "\(ping) ms ping", tone: StatusTone.forPing(ping))
            case .error(let message):
                StatusDot(tone: .bad, size: 7)
                Text(message)
                    .foregroundStyle(Theme.loss)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(Theme.text(12))
        .padding(.top, 2)
    }
}

/// The headline figure: the last dictation's end-to-end time, with its parts.
private struct LatencyHeroCard: View {
    @ObservedObject var app: AppController

    var body: some View {
        let dictations = app.dictationHistory
        SheetCard(padding: 16) {
            if let latest = dictations.first {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .firstTextBaseline) {
                            Text("Last dictation")
                                .font(Theme.text(12.5, .medium))
                                .foregroundStyle(Theme.ink3)
                            Text(formatTimestamp(latest.timestamp))
                                .font(Theme.text(12.5))
                                .foregroundStyle(Theme.ink3)
                            Spacer()
                            Pill(text: latest.backendLabel, symbol: latest.isLocal ? "cpu" : "network")
                        }

                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text("\(latest.totalMs)")
                                .font(Theme.rounded(48, .bold))
                                .foregroundStyle(Theme.ink)
                            Text("ms")
                                .font(Theme.rounded(20, .semibold))
                                .foregroundStyle(Theme.ink3)
                            StatusDot(tone: StatusTone.forTotal(latest.totalMs), size: 9)
                                .padding(.leading, 4)
                                .alignmentGuide(.firstTextBaseline) { d in d[.bottom] + 4 }
                            Spacer()
                        }
                    }

                    HStack(spacing: 12) {
                        StatBlock(label: "\(latest.engineLabel) inference", value: "\(latest.inferMs)", unit: "ms")
                        if !latest.isLocal {
                            StatBlock(label: "Network", value: "\(latest.networkMs)", unit: "ms")
                        }
                        // Live ping sits in the endpoint row below; this card is about the take.
                        StatBlock(
                            label: "Audio",
                            value: String(format: "%.1f", Double(latest.audioDurationMs) / 1000),
                            unit: "s"
                        )
                        StatBlock(label: "Real-time", value: LatencyFormat.multiplier(latest.realtimeFactor))
                    }

                    Hairline()

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Recent")
                                .font(Theme.text(12, .semibold))
                                .foregroundStyle(Theme.ink2)
                            if let med = median(dictations.map(\.totalMs)) {
                                Text("median \(med) ms")
                                    .font(Theme.text(12))
                                    .foregroundStyle(Theme.ink3)
                            }
                            Spacer()
                            ChartLegend()
                        }
                        LatencyBarChart(entries: dictations, height: 54)
                    }
                }
            } else {
                // First launch: say what to press, not a row of empty figures.
                HStack(alignment: .center, spacing: 14) {
                    IconTile(symbol: "waveform", tint: Theme.indigo, size: 40)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Ready to dictate")
                            .font(Theme.rounded(17, .bold))
                            .foregroundStyle(Theme.ink)
                        Text("Hold to talk, or tap to start and stop. Latency for every take shows up here.")
                            .font(Theme.text(12.5))
                            .foregroundStyle(Theme.ink3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .layoutPriority(1)
                    Spacer(minLength: 8)
                    KeyCap(text: app.hotkeyPreset.shortLabel)
                }
            }
        }
    }
}

/// The hotkey drawn as a keyboard key, e.g. "⌥⌘".
private struct KeyCap: View {
    let text: String

    var body: some View {
        Text(text)
            .font(Theme.rounded(16, .semibold))
            .foregroundStyle(Theme.ink)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Theme.fill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Theme.ruleStrong, lineWidth: 0.5)
            )
            .fixedSize()
    }
}

private struct LocalModelCard: View {
    @ObservedObject var app: AppController
    @State private var confirmRemove = false

    private var models: LocalModelManager { app.localModels }

    var body: some View {
        SheetCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    IconTile(symbol: "cpu", tint: Theme.indigo, size: 34)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Parakeet TDT v3 · Core ML")
                            .font(Theme.text(13, .semibold))
                            .foregroundStyle(Theme.ink)
                        Text(statusLine)
                            .font(Theme.text(11.5))
                            .foregroundStyle(Theme.ink3)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .layoutPriority(1)
                    Spacer(minLength: 8)
                    if models.isDownloading || models.isRemoving {
                        ProgressView().controlSize(.small)
                    } else if models.isInstalled {
                        Button("Remove") { confirmRemove = true }
                            .buttonStyle(.kakeibo(.danger))
                            .fixedSize()
                            .confirmationDialog(
                                "Remove local Core ML model?",
                                isPresented: $confirmRemove
                            ) {
                                Button("Remove Model", role: .destructive) { app.removeLocalModel() }
                                Button("Cancel", role: .cancel) {}
                            } message: {
                                Text("Frees \(models.formattedSize) of disk space. You can download it again later.")
                            }
                    } else {
                        Button {
                            app.downloadLocalModel(switchWhenReady: false)
                        } label: {
                            Label("Download", systemImage: "arrow.down")
                                .fixedSize()
                        }
                        .buttonStyle(.kakeibo(.primary))
                        .fixedSize()
                    }
                }

                if models.isInstalled {
                    Hairline()
                    HStack(spacing: 12) {
                        StatBlock(label: "On disk", value: models.formattedSize)
                        StatBlock(label: "RAM when idle", value: "0", unit: "MB")
                        StatBlock(
                            label: "Helper",
                            value: models.isHelperRunning ? "Running" : "Idle",
                            tone: models.isHelperRunning ? .good : .idle
                        )
                    }
                }

                if let err = models.lastError {
                    Text(err)
                        .font(Theme.text(11.5))
                        .foregroundStyle(Theme.loss)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var statusLine: String {
        if models.isRemoving { return "Removing local Core ML model…" }
        if models.isDownloading { return models.downloadStatus }
        if models.isInstalled {
            return "Loads on demand and unloads when you switch back."
        }
        return "For offline dictation and fallback. About 600 MB."
    }
}

// MARK: - Audio & Hotkey

private struct AudioPage: View {
    @ObservedObject var app: AppController

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 0) {
                SectionCaption(title: "Hotkey")
                SheetCard(padding: 14) {
                    VStack(alignment: .leading, spacing: 12) {
                        VStack(alignment: .leading, spacing: 6) {
                            SettingRow(
                                title: "Dictation key",
                                symbol: "keyboard",
                                verticalPadding: 2
                            ) {
                                KakeiboMenuPicker(title: app.hotkeyPreset.label, maxWidth: nil) {
                                    Picker("Dictation key", selection: $app.hotkeyPreset) {
                                        ForEach(HotkeyPreset.allCases) { preset in
                                            Text(preset.label).tag(preset)
                                        }
                                    }
                                    .pickerStyle(.inline)
                                    .labelsHidden()
                                }
                                .fixedSize()
                            }

                            HStack(spacing: 18) {
                                gestureHint("Hold", "to talk")
                                gestureHint("Tap", "to toggle")
                                gestureHint("Esc", "to cancel")
                                Spacer(minLength: 0)
                            }
                            .padding(.leading, 32)
                        }

                        Hairline()

                        SettingRow(
                            title: "Paste last transcript",
                            symbol: "doc.on.clipboard",
                            verticalPadding: 2
                        ) {
                            KakeiboMenuPicker(title: app.pasteLastHotkeyPreset.label, maxWidth: nil) {
                                Picker("Paste last transcript", selection: $app.pasteLastHotkeyPreset) {
                                    ForEach(PasteLastHotkeyPreset.allCases) { preset in
                                        Text(preset.label).tag(preset)
                                    }
                                }
                                .pickerStyle(.inline)
                                .labelsHidden()
                            }
                            .fixedSize()
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 0) {
                SectionCaption(
                    title: "Microphone",
                    trailing: "\(app.inputDevices.count) input\(app.inputDevices.count == 1 ? "" : "s")"
                )
                MicrophoneList(app: app)
            }
        }
    }

    private func gestureHint(_ key: String, _ effect: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(key)
                .font(Theme.text(11.5, .semibold))
                .foregroundStyle(Theme.ink2)
            Text(effect)
                .font(Theme.text(11.5))
                .foregroundStyle(Theme.ink3)
                .lineLimit(1)
        }
    }
}

// MARK: - General

private struct GeneralPage: View {
    @ObservedObject var app: AppController

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 0) {
                SectionCaption(title: "Startup")
                SheetCard(padding: 0) {
                    VStack(alignment: .leading, spacing: 0) {
                        ToggleRow(
                            title: "Open at login",
                            detail: "Starts quietly in the menu bar when you sign in.",
                            verticalPadding: 11,
                            isOn: Binding(
                                get: { app.launchAtLogin },
                                set: { app.setLaunchAtLogin($0) }
                            )
                        )
                        .padding(.horizontal, 14)

                        if app.launchAtLoginRequiresApproval {
                            Hairline(inset: 14)
                            HStack(spacing: 10) {
                                Text("Allow Ponder under System Settings -> Login Items to finish enabling.")
                                    .font(Theme.text(12))
                                    .foregroundStyle(Theme.ink3)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 8)
                                Button("Open Login Items") {
                                    app.openLoginItemsSettings()
                                }
                                .buttonStyle(.kakeibo(.secondary, compact: true))
                                .fixedSize()
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                        } else if let err = app.launchAtLoginError {
                            Hairline(inset: 14)
                            Text(err)
                                .font(Theme.text(12))
                                .foregroundStyle(Theme.loss)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 0) {
                SectionCaption(title: "Feedback")
                SheetCard(padding: 0) {
                    VStack(spacing: 0) {
                        ToggleRow(
                            title: "Sound cues",
                            detail: "A short chime the instant the key goes down and up.",
                            verticalPadding: 11,
                            isOn: $app.playSounds
                        )
                        .padding(.horizontal, 14)

                        Hairline(inset: 14)

                        ToggleRow(
                            title: "Floating status capsule",
                            detail: "Listening, transcribing and latency at the bottom of the screen.",
                            verticalPadding: 11,
                            isOn: $app.showOverlayHUD
                        )
                        .padding(.horizontal, 14)
                    }
                }
            }
        }
    }
}

/// Every input as a row; click one to choose it. A chosen mic that has gone
/// away stays listed so you can see why the default is being used.
private struct MicrophoneList: View {
    @ObservedObject var app: AppController

    var body: some View {
        VStack(spacing: 0) {
            MicRow(
                name: "System Default",
                detail: "Whatever input macOS Sound settings use",
                symbol: "desktopcomputer",
                selected: app.inputDeviceUID.isEmpty
            ) {
                app.inputDeviceUID = ""
            }

            ForEach(app.inputDevices) { dev in
                Hairline(inset: 46)
                MicRow(
                    name: dev.name,
                    detail: nil,
                    symbol: "mic",
                    selected: app.inputDeviceUID == dev.uid
                ) {
                    app.inputDeviceUID = dev.uid
                }
            }

            if app.pinnedMicDisconnected {
                Hairline(inset: 46)
                HStack(spacing: 12) {
                    Image(systemName: "mic.slash")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.warn)
                        .frame(width: 20)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Chosen mic unplugged")
                            .font(Theme.text(13, .semibold))
                            .foregroundStyle(Theme.ink)
                        Text("Using System Default until it's back")
                            .font(Theme.text(11.5))
                            .foregroundStyle(Theme.ink2)
                    }
                    Spacer()
                    Button("Use Default") { app.inputDeviceUID = "" }
                        .buttonStyle(.kakeibo(.secondary, compact: true))
                        .fixedSize()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: Theme.radiusCard, style: .continuous))
        .sheetSurface()
    }
}

private struct MicRow: View {
    let name: String
    let detail: String?
    let symbol: String
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(selected ? Theme.indigo : Theme.ink3)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                        .font(Theme.text(13, selected ? .semibold : .regular))
                        .foregroundStyle(Theme.ink)
                        .lineLimit(1)
                    if let detail {
                        Text(detail)
                            .font(Theme.text(11.5))
                            .foregroundStyle(Theme.ink3)
                    }
                }
                Spacer()
                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(Theme.indigo)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(hovering ? Theme.fill.opacity(0.55) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - Vocabulary

/// "Synced", "Local" or "Offline", on the Vocabulary title row.
private struct VocabSyncPill: View {
    @ObservedObject var app: AppController

    private var state: VocabSyncState {
        // A list that synced earlier is still "Offline" once the server drops.
        if case .error = app.endpointStatus, app.backendMode == .network { return .offline }
        return app.vocabStore.syncState
    }

    private var tone: StatusTone {
        switch state {
        case .synced: return .good
        case .local: return .idle
        case .offline: return .caution
        }
    }

    var body: some View {
        Pill(text: state.label, tone: tone)
            .help(state.detail)
    }
}

private struct VocabularyPage: View {
    private enum Field: Hashable {
        case word
        case heard
        case written
    }

    @ObservedObject var app: AppController
    @State private var newWord = ""
    @State private var newHeard = ""
    @State private var newWritten = ""
    @FocusState private var focusedField: Field?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 0) {
                SectionCaption(
                    title: "Words",
                    trailing: app.vocabStore.config.words.isEmpty ? nil : "\(app.vocabStore.config.words.count)"
                )
                SheetCard {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 8) {
                            TextField("Add a word, e.g. AVAudioEngine, Tailscale, ClickHouse", text: $newWord)
                                .focused($focusedField, equals: .word)
                                .kakeiboField(focused: focusedField == .word)
                                .onSubmit(addWord)
                            Button("Add", action: addWord)
                                .buttonStyle(.kakeibo(.primary))
                                .fixedSize()
                                .disabled(newWord.trimmingCharacters(in: .whitespaces).isEmpty)
                        }

                        if !app.vocabStore.config.words.isEmpty {
                            FlowLayout(spacing: 6, lineSpacing: 6) {
                                ForEach(app.vocabStore.config.words, id: \.self) { word in
                                    WordChip(word: word) {
                                        if app.vocabStore.removeWord(word) {
                                            app.saveVocabChanges()
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 0) {
                SectionCaption(title: "Replacements", trailing: "heard → written")
                SheetCard {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(alignment: .bottom, spacing: 8) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Heard")
                                    .font(Theme.text(11.5, .medium))
                                    .foregroundStyle(Theme.ink3)
                                TextField("Heard", text: $newHeard, prompt: Text("e.g. rtx 2080 t"))
                                    .focused($focusedField, equals: .heard)
                                    .kakeiboField(focused: focusedField == .heard)
                                    .onSubmit(addAlias)
                            }

                            Image(systemName: "arrow.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Theme.ink4)
                                .frame(height: 30)

                            VStack(alignment: .leading, spacing: 4) {
                                Text("Written")
                                    .font(Theme.text(11.5, .medium))
                                    .foregroundStyle(Theme.ink3)
                                TextField("Written", text: $newWritten, prompt: Text("e.g. RTX 2080 Ti"))
                                    .focused($focusedField, equals: .written)
                                    .kakeiboField(focused: focusedField == .written)
                                    .onSubmit(addAlias)
                            }

                            Button("Add", action: addAlias)
                                .buttonStyle(.kakeibo(.primary))
                                .fixedSize()
                                .disabled(
                                    newHeard.trimmingCharacters(in: .whitespaces).isEmpty ||
                                    newWritten.trimmingCharacters(in: .whitespaces).isEmpty
                                )
                        }

                        let sortedKeys = app.vocabStore.config.aliases.keys.sorted()
                        if !sortedKeys.isEmpty {
                            Hairline()
                                .padding(.top, 12)
                                .padding(.bottom, 4)

                            VStack(spacing: 0) {
                                ForEach(Array(sortedKeys.enumerated()), id: \.element) { index, key in
                                    if index > 0 { Hairline() }
                                    ReplacementRow(
                                        heard: key,
                                        written: app.vocabStore.config.aliases[key] ?? ""
                                    ) {
                                        if app.vocabStore.removeAlias(key: key) {
                                            app.saveVocabChanges()
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func addWord() {
        guard !newWord.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        let changed = app.vocabStore.addWord(newWord)
        newWord = ""
        if changed {
            app.saveVocabChanges()
        }
    }

    /// Return in either field adds the pair once both halves are filled in;
    /// a half-typed pair is left alone rather than wiped.
    private func addAlias() {
        guard !newHeard.trimmingCharacters(in: .whitespaces).isEmpty,
              !newWritten.trimmingCharacters(in: .whitespaces).isEmpty
        else { return }
        let changed = app.vocabStore.setAlias(heard: newHeard, written: newWritten)
        newHeard = ""
        newWritten = ""
        if changed {
            app.saveVocabChanges()
        }
    }
}

private struct ReplacementRow: View {
    let heard: String
    let written: String
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text(heard)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(Theme.ink3)
                .lineLimit(1)
                .truncationMode(.middle)
            Image(systemName: "arrow.right")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(Theme.ink4)
            Text(written)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(Theme.ink)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            TrashIconButton(
                help: "Remove replacement",
                accessibilityLabel: "Remove replacement \(heard)",
                action: onRemove
            )
        }
        .padding(.vertical, 6)
    }
}

private struct WordChip: View {
    let word: String
    let onRemove: () -> Void
    @State private var hoveringRemove = false

    var body: some View {
        HStack(spacing: 2) {
            Text(word)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle(Theme.ink)
                .lineLimit(1)
            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(hoveringRemove ? Theme.ink : Theme.ink3)
                    .frame(width: 14, height: 14)
                    .background(hoveringRemove ? Theme.fillHover : Theme.fill, in: Circle())
                    .frame(width: 22, height: 22)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .onHover { hoveringRemove = $0 }
            .help("Remove \(word)")
            .accessibilityLabel("Remove \(word)")
        }
        .padding(.leading, 10)
        .padding(.trailing, 2)
        .padding(.vertical, 1)
        .background(Theme.sheet, in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.ruleStrong, lineWidth: 0.5))
    }
}

// MARK: - History

private struct HistoryPage: View {
    @ObservedObject var app: AppController
    @State private var copiedID: UUID?
    @State private var copyResetTask: Task<Void, Never>?
    @State private var confirmClear = false

    var body: some View {
        let dictations = app.dictationHistory
        VStack(alignment: .leading, spacing: 18) {
            if !app.fileJobs.isEmpty {
                FileJobsCard(app: app)
            }

            if !app.failedRecordings.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    SectionCaption(
                        title: "Unsent recordings",
                        trailing: "\(app.failedRecordings.count) saved"
                    )
                    VStack(spacing: 0) {
                        ForEach(Array(app.failedRecordings.enumerated()), id: \.element.id) { index, item in
                            if index > 0 { Hairline(inset: 14) }
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        StatusDot(tone: .caution, size: 7)
                                        Text(LatencyFormat.seconds(fromMs: item.audioDurationMs))
                                            .font(Theme.text(13, .semibold))
                                            .foregroundStyle(Theme.ink)
                                        Text(formatTimestamp(item.timestamp))
                                            .font(Theme.text(11.5))
                                            .foregroundStyle(Theme.ink3)
                                    }
                                    Text(item.errorMessage)
                                        .font(Theme.text(11.5))
                                        .foregroundStyle(Theme.ink3)
                                        .lineLimit(2)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .layoutPriority(1)
                                Spacer(minLength: 8)
                                Button {
                                    app.retryFailedRecording(item)
                                } label: {
                                    Label("Retry & Copy", systemImage: "arrow.clockwise")
                                        .fixedSize()
                                }
                                .buttonStyle(.kakeibo(.primary, compact: true))
                                .fixedSize()
                                .disabled(app.isTranscribing || app.isRecording)

                                TrashIconButton(
                                    help: "Delete saved recording",
                                    accessibilityLabel: "Delete saved recording"
                                ) {
                                    app.dismissFailedRecording(item)
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 11)
                        }
                    }
                    .accentSheetSurface(Theme.warn)
                }
            }

            if app.history.isEmpty {
                SheetCard(padding: 24) {
                    VStack(spacing: 8) {
                        IconTile(symbol: "waveform", tint: Theme.indigo, size: 40)
                        Text("No dictations yet")
                            .font(Theme.rounded(17, .bold))
                            .foregroundStyle(Theme.ink)
                            .padding(.top, 2)
                        Text("Hold or tap \(app.hotkeyPreset.shortLabel) to dictate. Each take lands here.")
                            .font(Theme.text(12.5))
                            .foregroundStyle(Theme.ink3)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity)
                }

                AudioRetentionCard(app: app)
            } else {
                SheetCard {
                    VStack(alignment: .leading, spacing: 12) {
                        // Latency figures are about dictation; transcribed files are left out.
                        HStack(spacing: 12) {
                            StatBlock(label: "Dictations", value: "\(dictations.count)")
                            StatBlock(label: "Median", value: "\(median(dictations.map(\.totalMs)) ?? 0)", unit: "ms")
                            StatBlock(label: "Fastest", value: "\(dictations.map(\.totalMs).min() ?? 0)", unit: "ms")
                            StatBlock(
                                label: "Median speed",
                                value: LatencyFormat.multiplier(medianDouble(dictations.compactMap(\.realtimeFactor)))
                            )
                        }
                        LatencyBarChart(entries: dictations, height: 44)
                        HStack {
                            ChartLegend()
                            Spacer()
                            Button("Clear History") {
                                confirmClear = true
                            }
                            .buttonStyle(.kakeibo(.danger, compact: true))
                            .fixedSize()
                            .confirmationDialog(
                                "Clear all dictation history?",
                                isPresented: $confirmClear
                            ) {
                                Button("Clear History", role: .destructive) { app.clearHistory() }
                                Button("Cancel", role: .cancel) {}
                            } message: {
                                Text("Transcripts and their audio on this Mac are deleted. Unsent recordings are kept.")
                            }
                        }
                    }
                }

                AudioRetentionCard(app: app)

                LazyVStack(spacing: 0) {
                    ForEach(Array(app.history.enumerated()), id: \.element.id) { index, entry in
                        if index > 0 { Hairline(inset: 14) }
                        HistoryRow(
                            entry: entry,
                            copied: copiedID == entry.id,
                            onCopy: {
                                app.copyToPasteboard(entry.text)
                                copiedID = entry.id
                                copyResetTask?.cancel()
                                copyResetTask = Task {
                                    try? await Task.sleep(for: .seconds(1.4))
                                    guard !Task.isCancelled else { return }
                                    if copiedID == entry.id { copiedID = nil }
                                }
                            },
                            onRevealAudio: entry.hasAudio ? { app.revealAudio(for: entry) } : nil
                        )
                    }
                }
                // Keep the hover fill of the first and last rows inside the corners.
                .clipShape(RoundedRectangle(cornerRadius: Theme.radiusCard, style: .continuous))
                .sheetSurface()
            }
        }
    }
}

/// The "Keep audio" switch and the size of what is saved, under the History stats.
private struct AudioRetentionCard: View {
    @ObservedObject var app: AppController
    @State private var offerDeleteOnDisable = false
    @State private var confirmDelete = false

    private var savedSize: String {
        ByteCountFormatter.string(fromByteCount: Int64(app.savedAudioBytes), countStyle: .file)
    }

    private var budgetSize: String {
        ByteCountFormatter.string(fromByteCount: Int64(HistoryStore.audioBudgetBytes), countStyle: .file)
    }

    var body: some View {
        SheetCard(padding: 0) {
            VStack(spacing: 0) {
                ToggleRow(
                    title: "Keep audio for \(HistoryStore.retentionDays) days",
                    detail: "Saves each dictation as a WAV on this Mac, next to its transcript. Up to \(budgetSize); the oldest audio goes first.",
                    verticalPadding: 11,
                    isOn: Binding(
                        get: { app.keepAudio },
                        set: { newValue in
                            app.keepAudio = newValue
                            if !newValue && app.savedAudioBytes > 0 {
                                offerDeleteOnDisable = true
                            }
                        }
                    )
                )
                .padding(.horizontal, 14)
                .confirmationDialog(
                    "Delete the audio already saved?",
                    isPresented: $offerDeleteOnDisable
                ) {
                    Button("Delete Audio", role: .destructive) { app.deleteSavedAudio() }
                    Button("Keep Until It Expires", role: .cancel) {}
                } message: {
                    Text("New dictations won't save audio. \(savedSize) is saved from earlier dictations. Transcripts stay either way.")
                }

                if app.savedAudioBytes > 0 {
                    Hairline(inset: 14)
                    SettingRow(
                        title: "Saved audio",
                        detail: "\(savedSize) of \(budgetSize)",
                        verticalPadding: 9
                    ) {
                        HStack(spacing: 6) {
                            Button("Show in Finder") { app.revealRecordingsFolder() }
                                .buttonStyle(.kakeibo(.secondary, compact: true))
                                .fixedSize()
                            Button("Delete") { confirmDelete = true }
                                .buttonStyle(.kakeibo(.danger, compact: true))
                                .fixedSize()
                                .confirmationDialog(
                                    "Delete all saved audio?",
                                    isPresented: $confirmDelete
                                ) {
                                    Button("Delete Audio", role: .destructive) { app.deleteSavedAudio() }
                                    Button("Cancel", role: .cancel) {}
                                } message: {
                                    Text("Deletes \(savedSize) of recordings. Transcripts stay in History.")
                                }
                        }
                    }
                    .padding(.horizontal, 14)
                }
            }
        }
    }
}

private func formatTimestamp(_ date: Date) -> String {
    if Calendar.current.isDateInToday(date) {
        return date.formatted(date: .omitted, time: .shortened)
    }
    return date.formatted(date: .abbreviated, time: .shortened)
}

private struct HistoryRow: View {
    let entry: TranscriptEntry
    let copied: Bool
    let onCopy: () -> Void
    /// Set only when the entry has saved audio.
    var onRevealAudio: (() -> Void)?
    @State private var hovering = false

    private var metadataLine: String {
        var parts = ["\(entry.inferMs) ms \(entry.engineLabel)"]
        if !entry.isLocal {
            parts.append("\(entry.networkMs) ms net")
        }
        parts.append(LatencyFormat.seconds(fromMs: entry.audioDurationMs))
        return parts.joined(separator: " · ")
    }

    /// "12:04", or for a file that stopped early, "Incomplete · 4:10 of 12:04".
    private var fileDetail: String { entry.fileDetail }

    var body: some View {
        Button(action: onCopy) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .center) {
                    Text(formatTimestamp(entry.timestamp))
                        .font(Theme.text(11.5, .medium))
                        .foregroundStyle(Theme.ink3)
                    Text("· \(entry.backendLabel)")
                        .font(Theme.text(11.5))
                        .foregroundStyle(Theme.ink3)
                    Spacer()
                    // Keep both labels laid out inside a fixed-height ZStack so swapping
                    // `doc.on.doc` <-> `checkmark` never shifts row height.
                    ZStack(alignment: .trailing) {
                        Label("Copied", systemImage: "checkmark")
                            .opacity(copied ? 1 : 0)
                            .accessibilityHidden(!copied)
                        Label("Copy", systemImage: "doc.on.doc")
                            .opacity(!copied && hovering ? 1 : 0)
                            .accessibilityHidden(copied || !hovering)
                    }
                    .font(Theme.text(11.5, .semibold))
                    .foregroundStyle(Theme.indigo)
                    .frame(height: 16)
                }
                Text(entry.preview)
                    .font(Theme.text(13))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let fileName = entry.sourceFileName {
                    // Where a dictation shows its timing, a file shows its name and length.
                    HStack(spacing: 8) {
                        FileNamePill(name: fileName)
                        Text(fileDetail)
                            .font(Theme.text(11.5, entry.isIncomplete ? .semibold : .regular))
                            .foregroundStyle(entry.isIncomplete ? Theme.warn : Theme.ink3)
                            .lineLimit(1)
                            .fixedSize()
                    }
                } else {
                    HStack(spacing: 8) {
                        LatencyPill(entry: entry)
                        Text(metadataLine)
                            .font(Theme.text(11.5))
                            .foregroundStyle(Theme.ink3)
                            .lineLimit(1)
                    }
                    // Room for the audio button, which sits outside the row's copy button.
                    .padding(.trailing, onRevealAudio == nil ? 0 : 30)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(hovering ? Theme.fill.opacity(0.55) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Click to copy")
        .overlay(alignment: .bottomTrailing) {
            if let onRevealAudio {
                RevealAudioButton(action: onRevealAudio)
                    .padding(.trailing, 10)
                    .padding(.bottom, 8)
            }
        }
        .contextMenu {
            Button("Copy Text", action: onCopy)
            if let onRevealAudio {
                Button("Show Audio in Finder", action: onRevealAudio)
            }
        }
    }
}

/// A transcribed file's name, in a History row and the popover's Latest card, shortened from the
/// middle when long.
struct FileNamePill: View {
    let name: String

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "doc")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Theme.ink3)
            Text(name)
                .font(Theme.text(11.5, .semibold))
                .foregroundStyle(Theme.ink2)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(Theme.fill, in: Capsule())
    }
}

// MARK: - Transcribing files

/// "Transcribe file…" in the History title row: pick audio or video files to transcribe.
private struct TranscribeFileButton: View {
    @ObservedObject var app: AppController

    var body: some View {
        Button(action: choose) {
            Label("Transcribe file…", systemImage: "waveform.badge.plus")
                .fixedSize()
        }
        .buttonStyle(.kakeibo(.secondary, compact: true))
        .fixedSize()
        .help("Transcribe audio or video files. You can also drop them here or on the menu bar icon.")
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.message = "Choose audio or video files. Each transcript is copied when it's done and kept in History."
        panel.prompt = "Transcribe"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.audiovisualContent]
        let app = self.app
        panel.begin { response in
            guard response == .OK else { return }
            let urls = panel.urls
            MainActor.assumeIsolated { app.transcribeFiles(urls) }
        }
    }
}

/// Files dropped anywhere on the History page are transcribed.
private struct FileDropTarget: ViewModifier {
    let enabled: Bool
    let app: AppController
    @State private var targeted = false

    func body(content: Content) -> some View {
        content
            .onDrop(of: enabled ? [UTType.fileURL] : [], isTargeted: $targeted) { providers in
                loadFileURLs(providers) { urls in app.transcribeFiles(urls) }
                return true
            }
            .overlay {
                if targeted && enabled {
                    RoundedRectangle(cornerRadius: Theme.radiusCard, style: .continuous)
                        .strokeBorder(Theme.indigo, style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                        .background(
                            Theme.indigo.opacity(0.05),
                            in: RoundedRectangle(cornerRadius: Theme.radiusCard, style: .continuous)
                        )
                        .overlay(alignment: .top) {
                            Pill(text: "Drop to transcribe", tint: Theme.indigo, symbol: "waveform")
                                .padding(.top, 10)
                        }
                        .padding(.leading, 12)
                        .padding(.trailing, 14)
                        .padding(.bottom, 12)
                        .allowsHitTesting(false)
                }
            }
    }

    /// Resolves every dropped item, then hands back the file URLs in the order they were dropped.
    private func loadFileURLs(_ providers: [NSItemProvider], then done: @escaping @MainActor ([URL]) -> Void) {
        let collected = DroppedURLs()
        let group = DispatchGroup()
        for (index, provider) in providers.enumerated() where provider.canLoadObject(ofClass: URL.self) {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url, url.isFileURL { collected.set(url, at: index) }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            MainActor.assumeIsolated { done(collected.ordered) }
        }
    }
}

private final class DroppedURLs: @unchecked Sendable {
    private let lock = NSLock()
    private var byIndex: [Int: URL] = [:]

    func set(_ url: URL, at index: Int) {
        lock.lock()
        byIndex[index] = url
        lock.unlock()
    }

    var ordered: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return byIndex.keys.sorted().compactMap { byIndex[$0] }
    }
}

/// The running file, those queued behind it, and any that failed, at the top of History.
private struct FileJobsCard: View {
    @ObservedObject var app: AppController

    private var queuedCount: Int { app.fileJobs.filter { $0.status == .queued }.count }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionCaption(title: "Files", trailing: queuedCount > 0 ? "\(queuedCount) queued" : nil)
            VStack(spacing: 0) {
                ForEach(Array(app.fileJobs.enumerated()), id: \.element.id) { index, job in
                    if index > 0 { Hairline(inset: 14) }
                    FileJobRow(job: job) { app.cancelFileJob(job.id) }
                }
            }
            .sheetSurface()
        }
    }
}

private struct FileJobRow: View {
    let job: FileJob
    let onCancel: () -> Void

    private var failure: String? {
        if case .failed(let message) = job.status { return message }
        return nil
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 7) {
                    statusDot
                    Text(job.name)
                        .font(Theme.text(13, .semibold))
                        .foregroundStyle(Theme.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 6)
                    Text(detail)
                        .font(Theme.text(11.5, .medium))
                        .foregroundStyle(Theme.ink3)
                        .lineLimit(1)
                        .fixedSize()
                }
                if job.isRunning {
                    Group {
                        if let fraction = job.fraction {
                            ProgressView(value: fraction)
                        } else {
                            ProgressView()
                        }
                    }
                    .progressViewStyle(.linear)
                    .tint(Theme.indigo)
                    .controlSize(.small)
                    .padding(.leading, 14)
                }
                if let failure {
                    Text(failure)
                        .font(Theme.text(11.5))
                        .foregroundStyle(Theme.ink3)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 14)
                }
            }
            .layoutPriority(1)

            if job.isRunning {
                Button("Cancel", action: onCancel)
                    .buttonStyle(.kakeibo(.danger, compact: true))
                    .fixedSize()
                    .help("Stop. The text so far is kept in History.")
            } else {
                IconCircleButton(symbol: "xmark", help: failure == nil ? "Remove from queue" : "Dismiss", action: onCancel)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    @ViewBuilder
    private var statusDot: some View {
        switch job.status {
        case .running: PulsingDot(color: Theme.indigo, size: 7)
        case .queued: StatusDot(tone: .idle, size: 7)
        case .failed: StatusDot(tone: .caution, size: 7)
        }
    }

    private var detail: String {
        switch job.status {
        case .running: return job.positionText
        case .queued: return "Queued"
        case .failed: return "Stopped"
        }
    }
}

/// Marks a History entry that has saved audio; click to select the WAV in Finder.
private struct RevealAudioButton: View {
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "waveform")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(hovering ? Theme.indigo : Theme.ink3)
                .frame(width: 24, height: 22)
                .background(
                    hovering ? Theme.indigo.opacity(0.10) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Show audio in Finder")
        .accessibilityLabel("Show audio in Finder")
    }
}
