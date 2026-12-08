import AppKit
import SwiftUI

/// The 324 pt Kakeibo popover hosted inside the borderless rounded status-bar panel.
struct MenuBarPopover: View {
    @ObservedObject var app: AppController
    var onOpenSettings: () -> Void
    var onClose: () -> Void
    @State private var copiedEntryID: UUID?
    @State private var copyResetTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header

            if !app.accessibilityGranted || !app.microphoneGranted {
                PermissionsBanner(app: app)
            }

            VStack(alignment: .leading, spacing: 8) {
                ModeSwitcher(app: app)
                if app.showLocalDownloadPrompt && !app.localModels.isInstalled {
                    LocalDownloadPrompt(app: app)
                        .transition(.opacity)
                }
            }

            microphoneCard

            if let failed = app.failedRecordings.first {
                failedRecordingCard(failed)
            }

            latestCard

            footer
        }
        .padding(14)
        .frame(width: 324)
        .background(
            Theme.paper,
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Theme.ruleStrong, lineWidth: 0.5)
        )
        .animation(.easeOut(duration: 0.16), value: app.showLocalDownloadPrompt)
        .onAppear {
            app.refreshPermissions(prompt: false)
            app.refreshAudioDevices()
        }
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text("Ponder")
                    .font(Theme.rounded(20, .bold))
                    .foregroundStyle(Theme.ink)
                headerStatus
                Spacer()
                IconCircleButton(
                    symbol: "arrow.clockwise",
                    help: "Test connection and sync vocabulary",
                    spinning: app.endpointStatus == .checking
                ) {
                    Task { await app.testEndpointAndSync() }
                }
            }
            Text(app.statusSummaryLine)
                .font(Theme.text(12))
                .foregroundStyle(Theme.ink3)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    /// Exactly one status dot: inside the pill when there is a figure to show,
    /// standalone otherwise (recording, checking, offline).
    @ViewBuilder
    private var headerStatus: some View {
        if app.isRecording || app.isTranscribing {
            StatusDot(tone: app.statusTone, size: 8, pulsing: app.isRecording)
        } else if app.backendMode == .network, let ping = app.endpointStatus.pingMs {
            Pill(text: "\(ping) ms", tone: StatusTone.forPing(ping))
        } else if app.backendMode == .local {
            Pill(text: "Core ML", tone: app.statusTone)
        } else {
            StatusDot(tone: app.statusTone, size: 8)
        }
    }

    // MARK: Microphone

    private var microphoneCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: app.pinnedMicDisconnected ? "mic.slash.fill" : "mic.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(app.pinnedMicDisconnected ? Theme.warn : Theme.indigo)
                    .frame(width: 18)

                KakeiboMenuPicker(title: app.selectedMicLabel) {
                    Picker("Microphone", selection: $app.inputDeviceUID) {
                        Text("System Default").tag("")
                        if app.pinnedMicDisconnected {
                            Text("Disconnected mic")
                                .tag(app.inputDeviceUID)
                                .disabled(true)
                        }
                        if !app.inputDevices.isEmpty {
                            Divider()
                            ForEach(app.inputDevices) { dev in
                                Text(dev.name).tag(dev.uid)
                            }
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
            }
            if app.pinnedMicDisconnected {
                Text("Mic unplugged · using System Default")
                    .font(Theme.text(11.5, .medium))
                    .foregroundStyle(Theme.ink2)
                    .padding(.leading, 28)
            }
        }
        .padding(12)
        .sheetSurface()
    }

    // MARK: Failed recording recovery

    private func failedRecordingCard(_ item: FailedRecording) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                StatusDot(tone: .caution, size: 7)
                Text("Unsent recording · \(LatencyFormat.seconds(fromMs: item.audioDurationMs))")
                    .font(Theme.text(12, .semibold))
                    .foregroundStyle(Theme.ink)
                Spacer()
                if app.failedRecordings.count > 1 {
                    Pill(text: "+\(app.failedRecordings.count - 1) more")
                }
            }
            Text(item.errorMessage)
                .font(Theme.text(11.5))
                .foregroundStyle(Theme.ink3)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button {
                    app.retryFailedRecording(item)
                } label: {
                    Label("Retry & Copy", systemImage: "arrow.clockwise")
                        .fixedSize()
                }
                .buttonStyle(.kakeibo(.primary, compact: true))
                .disabled(app.isTranscribing || app.isRecording)

                Button("Delete Clip") {
                    app.dismissFailedRecording(item)
                }
                .buttonStyle(.kakeibo(.quiet, compact: true))
                .fixedSize()
                Spacer()
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accentSheetSurface(Theme.warn)
    }

    // MARK: Latest transcript

    @ViewBuilder
    private var latestCard: some View {
        // The newest entry, whether dictated or transcribed from a file. A file shows its name and
        // length where a dictation shows its timing, since a file's "latency" means nothing.
        if let latest = app.history.first {
            let isCopied = (copiedEntryID == latest.id)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Latest")
                        .font(Theme.text(12, .semibold))
                        .foregroundStyle(Theme.ink3)
                        .fixedSize()
                    Spacer()
                    if let fileName = latest.sourceFileName {
                        FileNamePill(name: fileName)
                    } else {
                        LatencyPill(entry: latest)
                    }
                }
                // `preview` is the whole text for a dictation and the opening of a file's
                // transcript, so an hour of text costs this card no more than one sentence.
                Text(latest.preview)
                    .font(Theme.text(13))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                Hairline()
                if latest.isFile {
                    fileFooter(latest, isCopied: isCopied)
                } else {
                    // One line always: drop the clip duration only for rare 4-digit GPU + 3-digit net timings
                    // that cannot share the 324 pt row with Copy (the duration is still in History).
                    ViewThatFits(in: .horizontal) {
                        latestFooter(latest, isCopied: isCopied, showDuration: true)
                        latestFooter(latest, isCopied: isCopied, showDuration: false)
                    }
                }
            }
            .padding(12)
            .sheetSurface()
        } else {
            HStack(spacing: 10) {
                Image(systemName: "waveform")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.indigo)
                    .frame(width: 18)
                Text("Hold or tap \(app.hotkeyPreset.shortLabel) to dictate.")
                    .font(Theme.text(12.5))
                    .foregroundStyle(Theme.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .sheetSurface()
        }
    }

    private func latestFooter(_ latest: TranscriptEntry, isCopied: Bool, showDuration: Bool) -> some View {
        HStack(spacing: 7) {
            breakdown("\(latest.inferMs) ms", latest.engineLabel)
            if !latest.isLocal {
                breakdown("\(latest.networkMs) ms", "net")
            }
            if showDuration {
                Text(LatencyFormat.seconds(fromMs: latest.audioDurationMs))
                    .font(Theme.text(11, .medium))
                    .foregroundStyle(Theme.ink3)
                    .lineLimit(1)
                    .fixedSize()
            }
            Spacer(minLength: 0)
            copyButton(latest, isCopied: isCopied)
        }
    }

    /// A file's length and word count (or how far an incomplete one got), then Copy, which copies
    /// the whole transcript.
    private func fileFooter(_ latest: TranscriptEntry, isCopied: Bool) -> some View {
        HStack(spacing: 7) {
            Text(latest.isIncomplete ? latest.fileDetail : "\(latest.fileDetail) · \(FileTranscription.words(latest.text))")
                .font(Theme.text(11.5, latest.isIncomplete ? .semibold : .medium))
                .foregroundStyle(latest.isIncomplete ? Theme.warn : Theme.ink3)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
            copyButton(latest, isCopied: isCopied)
        }
    }

    private func copyButton(_ latest: TranscriptEntry, isCopied: Bool) -> some View {
        Button {
            app.copyToPasteboard(latest.text)
            copiedEntryID = latest.id
            copyResetTask?.cancel()
            copyResetTask = Task {
                try? await Task.sleep(for: .seconds(1.4))
                guard !Task.isCancelled else { return }
                if copiedEntryID == latest.id { copiedEntryID = nil }
            }
        } label: {
            // Only the glyph flips to a checkmark inside a fixed 14x15 slot so neither
            // the row width nor the popover height ever shifts on click.
            HStack(spacing: 5) {
                ZStack {
                    Image(systemName: "checkmark")
                        .opacity(isCopied ? 1 : 0)
                    Image(systemName: "doc.on.doc")
                        .opacity(isCopied ? 0 : 1)
                }
                .frame(width: 14, height: 15)
                Text("Copy")
            }
            .fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(isCopied ? "Copied" : "Copy")
        }
        .buttonStyle(.kakeibo(.secondary, compact: true))
        .fixedSize()
    }

    private func breakdown(_ value: String, _ label: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            Text(value)
                .font(Theme.text(11.5, .semibold))
                .foregroundStyle(Theme.ink2)
                .lineLimit(1)
            Text(label)
                .font(Theme.text(11))
                .foregroundStyle(Theme.ink3)
                .lineLimit(1)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 8) {
            Button {
                onOpenSettings()
            } label: {
                Label("Settings", systemImage: "gearshape")
                    .fixedSize()
            }
            .buttonStyle(.kakeibo(.secondary, compact: true))
            .keyboardShortcut(",", modifiers: .command)

            Spacer()

            Button {
                onClose()
                app.localModels.stopHelper()
                NSApplication.shared.terminate(nil)
            } label: {
                Text("Quit")
                    .fixedSize()
            }
            .buttonStyle(.kakeibo(.danger, compact: true))
            .keyboardShortcut("q", modifiers: .command)
        }
        // Overlay, so the version sits in the middle of the row without moving the buttons
        // or changing the footer's height.
        .overlay { footerVersion }
        .padding(.top, 2)
    }

    /// Nothing for an unbundled `swift build`, which has no Info.plist version.
    @ViewBuilder
    private var footerVersion: some View {
        let version = AppVersion.current
        if let label = version.footerLabel {
            Text(label)
                .font(Theme.text(11))
                .foregroundStyle(Theme.ink4)
                .lineLimit(1)
                .fixedSize()
                .help(version.tooltip ?? label)
                .accessibilityLabel(version.accessibilityLabel)
        }
    }
}
