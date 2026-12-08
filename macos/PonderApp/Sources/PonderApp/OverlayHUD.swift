import AppKit
import os
import SwiftUI

enum HUDState: Equatable {
    case hidden
    case listening
    case transcribing(String)
    case done(totalMs: Int)
    case notice(String)
    case error(String)
    /// A file being transcribed: its name and how far it has got, e.g. "4:10 of 12:04".
    case fileProgress(name: String, position: String)
    /// A file finished, e.g. "Copied · 1,204 words".
    case fileDone(String)

    /// The case name only. Messages can quote errors, so logs never include them.
    var kind: String {
        switch self {
        case .hidden: return "hidden"
        case .listening: return "listening"
        case .transcribing: return "transcribing"
        case .done: return "done"
        case .notice: return "notice"
        case .error: return "error"
        case .fileProgress: return "fileProgress"
        case .fileDone: return "fileDone"
        }
    }
}

@MainActor
private final class HUDViewModel: ObservableObject {
    @Published var state: HUDState = .hidden
    /// Read directly by `ListeningGlyphRow`'s 30 Hz TimelineView so voice-level updates
    /// never invalidate `HUDContentView` or its `NSVisualEffectView`.
    var level: Float = 0.0
}

/// Fixed transparent floating panel that hosts a centered SwiftUI capsule.
/// Generous vertical margin keeps the soft capsule shadow unclipped at all times.
///
/// After every show the controller checks, off the hot path, that the panel really reached the
/// active Space. If it did not, it rebuilds the panel once and logs the facts needed to diagnose it
/// (subsystem `dev.pdito.ponder`, category `hud`).
@MainActor
final class OverlayHUDController {
    private static let panelWidth: CGFloat = 360
    private static let panelHeight: CGFloat = 76
    /// The window server reports a freshly ordered panel within ~10 ms, so a healthy show has
    /// always settled by the time this check runs.
    nonisolated private static let visibilityCheckDelay: Duration = .milliseconds(150)
    private static let osLog = OSLog(subsystem: "dev.pdito.ponder", category: "hud")
    private static let log = Logger(osLog)

    private let model = HUDViewModel()
    private var panel: NSPanel?
    private var hideTask: Task<Void, Never>?
    private var checkTask: Task<Void, Never>?
    private var spaceObserver: NSObjectProtocol?
    /// Per appearance of the HUD; reset once it is ordered out.
    private var rebuiltPanel = false
    private var awaitingRebuildResult = false
    private var reportedFailure = false
    private var reportedCovered = false

    /// File transcription has its own layer under dictation: a progress line while a file runs,
    /// and a short message when one ends. It shows only while no dictation state does. Dictation
    /// replaces it at once through `update`, and it comes back once dictation's HUD has hidden.
    /// With no file running none of this is set, and `update` behaves exactly as before.
    private var fileProgress: HUDState?
    private var fileNotice: HUDState?
    private var fileNoticeSeconds: Double = 0
    private var fileNoticeTask: Task<Void, Never>?
    /// True while the panel shows the file layer rather than a dictation state.
    private var showingFileLayer = false

    init() {}

    /// Call asynchronously after App launch (never inside @StateObject init) to pre-warm the panel.
    func warmUp() {
        ensurePanel()
    }

    func update(_ state: HUDState) {
        hideTask?.cancel()
        hideTask = nil

        if state == .hidden {
            endDictationState()
            return
        }

        if showingFileLayer {
            showingFileLayer = false
            // A file message cut short by dictation shows in full once dictation is done.
            fileNoticeTask?.cancel()
            fileNoticeTask = nil
        }
        ensurePanel()
        if state != .listening {
            model.level = 0
        }
        present(for: state)
        model.state = state
        scheduleVisibilityCheck()

        switch state {
        case .done:
            scheduleHide(after: 1.15)
        case .notice:
            scheduleHide(after: 2.0)
        case .error:
            scheduleHide(after: 2.3)
        default:
            break
        }
    }

    // MARK: - File layer

    /// The progress line of the file being transcribed, or nil when none is.
    func setFileProgress(_ state: HUDState?) {
        guard fileProgress != state else { return }
        fileProgress = state
        refreshFileLayerIfFree()
    }

    /// A message about a file that just ended. It shows for `seconds` once the HUD is free, ahead
    /// of the next file's progress.
    func showFileNotice(_ state: HUDState, seconds: Double) {
        fileNoticeTask?.cancel()
        fileNoticeTask = nil
        fileNotice = state
        fileNoticeSeconds = seconds
        refreshFileLayerIfFree()
    }

    /// Drops the file layer, for when the HUD is turned off.
    func clearFileLayer() {
        fileNoticeTask?.cancel()
        fileNoticeTask = nil
        fileNotice = nil
        fileProgress = nil
        refreshFileLayerIfFree()
    }

    /// Shows the file layer, or updates it in place, unless a dictation state is on screen.
    private func refreshFileLayerIfFree() {
        guard showingFileLayer || model.state == .hidden else { return }
        showFileLayer()
    }

    /// A dictation state has finished: the file layer takes the HUD back, or it hides.
    private func endDictationState() {
        showingFileLayer = false
        if fileNotice != nil || fileProgress != nil {
            showFileLayer()
        } else {
            hideAnimated()
        }
    }

    private func showFileLayer() {
        guard let next = fileNotice ?? fileProgress else {
            if showingFileLayer {
                showingFileLayer = false
                hideAnimated()
            }
            return
        }
        if fileNotice != nil, fileNoticeTask == nil {
            let seconds = fileNoticeSeconds
            fileNoticeTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(seconds))
                guard let self, !Task.isCancelled else { return }
                self.fileNoticeTask = nil
                self.fileNotice = nil
                self.refreshFileLayerIfFree()
            }
        }
        if showingFileLayer, model.state != .hidden, panel?.isVisible == true {
            // Already up: only the text changes, with no window-server work.
            if model.state != next { model.state = next }
            return
        }
        hideTask?.cancel()
        hideTask = nil
        showingFileLayer = true
        ensurePanel()
        model.level = 0
        present(for: next)
        model.state = next
        scheduleVisibilityCheck()
    }

    func updateLevel(_ rawLevel: Float) {
        guard model.state == .listening else { return }
        let target = min(1.0, max(0.0, rawLevel))
        model.level = target > model.level
            ? model.level * 0.35 + target * 0.65
            : model.level * 0.72 + target * 0.28
    }

    /// `state` is the state about to be shown; nil when re-placing the panel without a state change.
    private func present(for state: HUDState? = nil) {
        guard let panel else { return }
        // Choosing the screen can cost a window-server query on multi-display Macs, so do it when
        // an appearance starts and not on every state change. The listening → transcribing update
        // runs between key-up and the transcription request, where every millisecond counts.
        let startsAppearance = state == .listening
            || model.state == .hidden
            || !panel.isVisible
            || !panel.isOnActiveSpace
        if startsAppearance {
            positionOnActiveScreen()
        }
        // Still ordered in from an earlier Space (the last result was fading out when the user
        // switched to a full-screen app): order it out first so ordering in places it afresh.
        if panel.isVisible && !panel.isOnActiveSpace {
            panel.orderOut(nil)
        }
        panel.orderFrontRegardless()
    }

    private func hideAnimated() {
        model.level = 0
        model.state = .hidden
        checkTask?.cancel()
        checkTask = nil
        // Keep the panel visible long enough for the SwiftUI opacity/scale exit transition to finish.
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(240))
            guard let self, !Task.isCancelled, self.model.state == .hidden else { return }
            self.panel?.orderOut(nil)
            self.rebuiltPanel = false
            self.awaitingRebuildResult = false
            self.reportedFailure = false
            self.reportedCovered = false
        }
    }

    private func scheduleHide(after seconds: Double) {
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.endDictationState()
        }
    }

    // MARK: - Visibility check

    private func scheduleVisibilityCheck(after delay: Duration = OverlayHUDController.visibilityCheckDelay, confirmingCover: Bool = false) {
        checkTask?.cancel()
        checkTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled, self.model.state != .hidden else { return }
            self.verifyVisible(confirmingCover: confirmingCover)
        }
    }

    /// Confirms the panel is ordered in, on the active Space and on screen per the window server.
    /// If not, rebuilds the panel once for this appearance; a fresh window is placed afresh.
    private func verifyVisible(confirmingCover: Bool) {
        guard let panel else { return }
        let visibility = HUDVisibility(panel: panel)

        if visibility.isOnScreen {
            if awaitingRebuildResult {
                awaitingRebuildResult = false
                let facts = HUDDiagnostics.summary(panel: panel, state: model.state)
                Self.log.notice("HUD visible after rebuilding the panel. \(facts, privacy: .public)")
            }
            if !visibility.isUncovered && !reportedCovered {
                // Occlusion updates arrive asynchronously, so only report a cover that persists.
                if confirmingCover {
                    reportedCovered = true
                    let facts = HUDDiagnostics.summary(panel: panel, state: model.state)
                    Self.log.notice("HUD on screen but covered. \(facts, privacy: .public)")
                } else {
                    scheduleVisibilityCheck(after: .milliseconds(600), confirmingCover: true)
                }
                return
            }
            if Self.osLog.isEnabled(type: .debug) {
                let facts = HUDDiagnostics.summary(panel: panel, state: model.state)
                Self.log.debug("HUD visible. \(facts, privacy: .public)")
            }
            return
        }

        let facts = HUDDiagnostics.summary(panel: panel, state: model.state)
        if !rebuiltPanel {
            rebuiltPanel = true
            awaitingRebuildResult = true
            Self.log.error("HUD not visible after show; rebuilding the panel. \(facts, privacy: .public)")
            rebuildPanel()
            present()
            scheduleVisibilityCheck()
        } else if !reportedFailure {
            reportedFailure = true
            awaitingRebuildResult = false
            Self.log.error("HUD still not visible after rebuilding the panel. \(facts, privacy: .public)")
        }
    }

    // MARK: - Panel

    private func ensurePanel() {
        observeSpaceChanges()
        if panel != nil { return }
        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.panelWidth, height: Self.panelHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        // Shadow lives on the SwiftUI Capsule so it morphs cleanly with zero ghost artifacts.
        p.hasShadow = false
        // Status-bar level (as the popover) keeps the HUD above other apps' floating and
        // always-on-top windows, which full-screen apps also use.
        p.level = .statusBar
        p.ignoresMouseEvents = true
        // A nonactivating NSPanel with `.fullScreenAuxiliary` may join other apps' full-screen
        // Spaces. `.canJoinAllApplications` (macOS 13+) is AppKit's explicit opt-in for overlays
        // that do this.
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications, .stationary]
        // Never hidden with Ponder: not on deactivation, nor by Hide or another app's Hide Others.
        p.hidesOnDeactivate = false
        p.canHide = false
        p.isReleasedWhenClosed = false

        let view = NSHostingView(rootView: HUDContentView(model: model))
        view.sizingOptions = []
        p.contentView = view
        panel = p
    }

    private func rebuildPanel() {
        if let old = panel {
            old.orderOut(nil)
            old.contentView = nil
            old.close()
        }
        panel = nil
        ensurePanel()
    }

    /// Switching Spaces mid-dictation (or while a result is still showing) re-places the HUD on the
    /// new Space and checks it again.
    private func observeSpaceChanges() {
        guard spaceObserver == nil else { return }
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.model.state != .hidden, let panel = self.panel, panel.isVisible else { return }
                if !panel.isOnActiveSpace {
                    self.present()
                }
                self.scheduleVisibilityCheck()
            }
        }
    }

    private func positionOnActiveScreen() {
        guard let panel, let screen = HUDScreens.target() else { return }
        let frame = screen.visibleFrame
        let x = frame.midX - Self.panelWidth / 2
        let y = frame.minY + 9
        let target = NSRect(x: x, y: y, width: Self.panelWidth, height: Self.panelHeight)
        if panel.frame != target {
            panel.setFrame(target, display: false)
        }
    }
}

/// Picks the screen for the HUD.
@MainActor
private enum HUDScreens {
    /// The screen under the mouse, unless the frontmost app is full screen on another display:
    /// the HUD then goes over that app, where the dictated text lands.
    static func target() -> NSScreen? {
        let screens = NSScreen.screens
        let mouse = mouseScreen(in: screens)
        guard screens.count > 1, let window = frontmostWindow(in: screens), window.fillsScreen else { return mouse }
        return window.screen
    }

    static func mouseScreen(in screens: [NSScreen]) -> NSScreen? {
        screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
    }

    struct FrontmostWindow {
        let screen: NSScreen
        let fillsScreen: Bool
    }

    /// The frontmost app's topmost normal window, from the window server's on-screen list (front to
    /// back). Bounds and owner need no screen-recording permission.
    static func frontmostWindow(in screens: [NSScreen]) -> FrontmostWindow? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              let primary = screens.first,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return nil }

        for info in list {
            guard (info[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  (info[kCGWindowLayer as String] as? Int) == 0,
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width >= 200, bounds.height >= 200
            else { continue }
            // Window-server bounds have a top-left origin on the primary display.
            let rect = NSRect(x: bounds.minX, y: primary.frame.maxY - bounds.maxY, width: bounds.width, height: bounds.height)
            guard let screen = screens.first(where: { $0.frame.contains(NSPoint(x: rect.midX, y: rect.midY)) }) else { return nil }
            // Full-screen windows span the display; on notched displays they stop below the camera.
            // A maximized window with a hidden Dock also passes, which still puts the HUD over
            // the app being dictated into.
            let fills = rect.width >= screen.frame.width - 1 && rect.height >= screen.frame.height - 40
            return FrontmostWindow(screen: screen, fillsScreen: fills)
        }
        return nil
    }
}

/// Whether the panel really reached the screen: one window-server query for the panel itself.
@MainActor
private struct HUDVisibility {
    let isOnScreen: Bool
    let isUncovered: Bool

    init(panel: NSPanel) {
        isOnScreen = panel.isVisible
            && panel.isOnActiveSpace
            && HUDDiagnostics.windowServerInfo(panel)?.onScreen == true
            && NSScreen.screens.contains { $0.frame.intersects(panel.frame) }
        isUncovered = panel.occlusionState.contains(.visible)
    }
}

/// Facts for the log when the HUD misbehaves. Holds no dictated text or HUD message text.
@MainActor
private enum HUDDiagnostics {
    static func windowServerInfo(_ panel: NSPanel) -> (onScreen: Bool, layer: Int?)? {
        guard let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(panel.windowNumber)) as? [[String: Any]])?.first else {
            return nil
        }
        return (info[kCGWindowIsOnscreen as String] as? Bool ?? false, info[kCGWindowLayer as String] as? Int)
    }

    static func summary(panel: NSPanel, state: HUDState) -> String {
        let screens = NSScreen.screens
        let server = windowServerInfo(panel)
        let frontWindow = HUDScreens.frontmostWindow(in: screens)
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]

        func index(of screen: NSScreen?) -> String {
            guard let screen, let i = screens.firstIndex(where: { $0.frame == screen.frame }) else { return "none" }
            return String(i)
        }
        let panelScreen = screens.first { $0.frame.intersects(panel.frame) }

        let fields: [String] = [
            "state=\(state.kind)",
            "policy=\(policyName)",
            "appActive=\(NSApp.isActive)",
            "appHidden=\(NSApp.isHidden)",
            "settings=\(settingsState)",
            "visible=\(panel.isVisible)",
            "onActiveSpace=\(panel.isOnActiveSpace)",
            "serverOnScreen=\(server.map { String($0.onScreen) } ?? "unknown-window")",
            "serverLayer=\(server?.layer.map(String.init) ?? "none")",
            "occlusionVisible=\(panel.occlusionState.contains(.visible))",
            "level=\(panel.level.rawValue)",
            "behavior=0x\(String(panel.collectionBehavior.rawValue, radix: 16))",
            "window=\(panel.windowNumber)",
            "frame=\(Int(panel.frame.minX)),\(Int(panel.frame.minY)),\(Int(panel.frame.width))x\(Int(panel.frame.height))",
            "screens=\(screens.count)",
            "panelScreen=\(index(of: panelScreen))",
            "mouseScreen=\(index(of: HUDScreens.mouseScreen(in: screens)))",
            "frontApp=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none")",
            "frontWindowScreen=\(index(of: frontWindow?.screen))",
            "frontWindowFillsScreen=\(frontWindow?.fillsScreen ?? false)",
            "screenLocked=\(session?["CGSSessionScreenIsLocked"] as? Bool ?? false)",
        ]
        return fields.joined(separator: " ")
    }

    private static var policyName: String {
        switch NSApp.activationPolicy() {
        case .regular: return "regular"
        case .accessory: return "accessory"
        case .prohibited: return "prohibited"
        @unknown default: return "unknown"
        }
    }

    private static var settingsState: String {
        guard let window = NSApp.windows.first(where: { $0.identifier == MenuBarController.settingsWindowIdentifier }) else {
            return "not-open"
        }
        if window.isMiniaturized { return "minimized" }
        if !window.isVisible { return "closed" }
        return window.isOnActiveSpace ? "open-on-this-space" : "open-on-other-space"
    }
}

/// Active adaptive NSVisualEffectView backing so non-key floating capsules match Light and Dark
/// appearances without washing out to an inactive look.
private struct ActiveHUDMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        if nsView.material != .popover {
            nsView.material = .popover
        }
        if nsView.state != .active {
            nsView.state = .active
        }
    }
}

/// Frosted capsule centered inside the fixed transparent HUD panel.
///
/// `.listening`, `.transcribing` and `.done` share one fixed-size capsule (`CompactHUDRow`) whose
/// identity never changes, so the outer shape stays put while only its slots animate.
/// `.notice` and `.error` hug their text.
private struct HUDContentView: View {
    @ObservedObject var model: HUDViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if model.state != .hidden {
                capsuleContent
                    .frame(minHeight: 32)
                    .background {
                        ZStack {
                            ActiveHUDMaterial()
                            Theme.sheet.opacity(0.42)
                        }
                        .clipShape(Capsule())
                    }
                    .overlay(Capsule().strokeBorder(Theme.ruleStrong, lineWidth: 0.75))
                    .shadow(color: .black.opacity(0.20), radius: 8, y: 2)
                    .padding(.horizontal, 24)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.94)))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(reduceMotion ? .easeInOut(duration: 0.18) : .spring(response: 0.24, dampingFraction: 0.86), value: model.state)
    }

    private var compactPhase: CompactPhase? {
        switch model.state {
        case .listening: return .listening
        case .transcribing(let via): return .transcribing(fallback: via.contains("fallback"))
        case .done(let totalMs): return .done(totalMs: totalMs)
        case .hidden, .notice, .error, .fileProgress, .fileDone: return nil
        }
    }

    @ViewBuilder
    private var capsuleContent: some View {
        if let phase = compactPhase {
            // Single branch for all three phases keeps one persistent view identity.
            CompactHUDRow(model: model, phase: phase)
        } else if case .notice(let msg) = model.state {
            messageRow(symbol: "clock.arrow.circlepath", tint: Theme.indigo, text: msg)
        } else if case .error(let msg) = model.state {
            messageRow(symbol: "exclamationmark.triangle.fill", tint: Theme.loss, text: msg)
        } else if case .fileProgress(let name, let position) = model.state {
            fileProgressRow(name: name, position: position)
        } else if case .fileDone(let msg) = model.state {
            messageRow(symbol: "checkmark.circle.fill", tint: Theme.gain, text: msg)
        }
    }

    /// The name gives way first, from the middle, so the extension and the position stay readable.
    private func fileProgressRow(name: String, position: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "waveform")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.indigo)
            Text(name)
                .font(Theme.rounded(12, .semibold))
                .foregroundStyle(Theme.ink)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(position)
                .font(Theme.text(12, .medium))
                .foregroundStyle(Theme.ink3)
                .lineLimit(1)
                .fixedSize()
                .layoutPriority(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Transcribing \(name), \(position)")
    }

    private func messageRow(symbol: String, tint: Color, text: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tint)
            Text(text)
                .font(Theme.rounded(12, .semibold))
                .foregroundStyle(Theme.ink)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }
}

private enum CompactPhase: Equatable {
    case listening
    case transcribing(fallback: Bool)
    case done(totalMs: Int)

    var isDone: Bool {
        if case .done = self { return true }
        return false
    }

    /// Dot and bar tint: red while listening, indigo (amber for fallback) while transcribing.
    var tint: Color {
        switch self {
        case .listening, .done: return Theme.loss
        case .transcribing(let fallback): return fallback ? Theme.warn : Theme.indigo
        }
    }
}

/// Locked 96 × 34 capsule: a persistent 15 × 15 left slot (dot → check) and a clipped right
/// slot where the live bars roll up and out while the `ms` readout rolls up into place.
private struct CompactHUDRow: View {
    static let width: CGFloat = 96
    static let height: CGFloat = 34

    let model: HUDViewModel
    let phase: CompactPhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Holds the last result so the readout keeps its text while it fades back out.
    @State private var displayedMs = 0

    var body: some View {
        let done = phase.isDone

        HStack(spacing: 7) {
            ZStack {
                HUDStatusDot(phase: phase)
                    .opacity(done ? 0 : 1)
                    .scaleEffect(done && !reduceMotion ? 0.4 : 1)
                    .animation(reduceMotion ? .easeInOut(duration: 0.18) : .timingCurve(0.22, 1, 0.36, 1, duration: 0.22), value: done)

                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(StatusTone.forTotal(displayedMs).color)
                    .opacity(done ? 1 : 0)
                    .scaleEffect(done || reduceMotion ? 1 : 0.5)
                    .animation(reduceMotion ? .easeInOut(duration: 0.18) : .spring(response: 0.28, dampingFraction: 0.62), value: done)
            }
            .frame(width: 15, height: 15)

            ZStack {
                LiveBars(model: model, phase: phase)
                    .offset(y: done && !reduceMotion ? -7 : 0)
                    .opacity(done ? 0 : 1)
                    .blur(radius: done && !reduceMotion ? 1.5 : 0)
                    .animation(reduceMotion ? .easeInOut(duration: 0.18) : .timingCurve(0.22, 1, 0.36, 1, duration: 0.24), value: done)

                HStack(alignment: .firstTextBaseline, spacing: 1.5) {
                    Text(verbatim: "\(displayedMs)")
                        .font(Theme.rounded(13, .bold))
                        .monospacedDigit()
                        .foregroundStyle(Theme.ink)
                    Text(verbatim: "ms")
                        .font(Theme.text(10.5, .medium))
                        .foregroundStyle(Theme.ink3)
                }
                .fixedSize()
                .offset(y: done || reduceMotion ? 0 : 7)
                .opacity(done ? 1 : 0)
                .blur(radius: done || reduceMotion ? 0 : 1.5)
                .animation(reduceMotion ? .easeInOut(duration: 0.18) : .timingCurve(0.22, 1, 0.36, 1, duration: 0.26), value: done)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 18)
            // Clip the vertical roll to the slot, but let wide readouts use the capsule's side padding.
            .mask(Rectangle().padding(.horizontal, -10))
        }
        .padding(.leading, 12)
        .padding(.trailing, 11)
        .frame(width: Self.width, height: Self.height)
        .onChange(of: phase, initial: true) { _, newPhase in
            if case .done(let totalMs) = newPhase {
                displayedMs = totalMs
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        switch phase {
        case .listening: return "Listening"
        case .transcribing: return "Transcribing"
        case .done(let totalMs): return "Done in \(totalMs) milliseconds"
        }
    }
}

/// Red recording dot with a breathing halo; tints indigo/amber while transcribing.
private struct HUDStatusDot: View {
    let phase: CompactPhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let tint = phase.tint
        let coreScale: CGFloat = phase == .listening ? 1 : 0.92

        Group {
            if reduceMotion {
                dot(tint: tint, haloScale: 0.93, coreScale: coreScale)
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: phase.isDone)) { context in
                    let t = context.date.timeIntervalSinceReferenceDate
                    let pulse = CGFloat((sin(t * 4.5) + 1.0) * 0.5)
                    dot(tint: tint, haloScale: 0.86 + pulse * 0.32, coreScale: coreScale)
                }
            }
        }
        .animation(.easeOut(duration: 0.2), value: phase)
    }

    private func dot(tint: Color, haloScale: CGFloat, coreScale: CGFloat) -> some View {
        ZStack {
            Circle()
                .fill(tint.opacity(0.28))
                .frame(width: 14, height: 14)
                .scaleEffect(haloScale)
            Circle()
                .fill(tint)
                .frame(width: 7.5, height: 7.5)
                .scaleEffect(coreScale)
        }
        .frame(width: 15, height: 15)
    }
}

/// Five bars: voice-reactive (reading non-`@Published` `model.level` at 30 Hz) while listening,
/// an indigo/amber ripple while transcribing, frozen while the done readout rolls in.
private struct LiveBars: View {
    let model: HUDViewModel
    let phase: CompactPhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let weights: [CGFloat] = [0.48, 0.84, 1.0, 0.78, 0.52]

    var body: some View {
        let color = phase == .listening ? Theme.ink.opacity(0.88) : phase.tint

        Group {
            if reduceMotion {
                bars(color: color) { i in
                    phase == .listening
                        ? 4.5 + 8.0 * Self.weights[i]
                        : 5.0 + 7.0 * Self.weights[i]
                }
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: phase.isDone)) { context in
                    let t = context.date.timeIntervalSinceReferenceDate
                    let voice = CGFloat(model.level)
                    bars(color: color) { i in
                        if case .listening = phase {
                            let wave = CGFloat((sin(t * 6.5 + Double(i) * 0.95) + 1.0) * 0.5)
                            let idle = 3.5 + wave * 3.0
                            let boost = voice * 12.0 * Self.weights[i] * (0.72 + wave * 0.28)
                            return min(15.0, max(3.5, idle + boost))
                        }
                        let ripple = CGFloat((sin(t * 9.0 - Double(i) * 0.85) + 1.0) * 0.5)
                        return 4.5 + ripple * 8.5
                    }
                }
            }
        }
        .animation(.easeOut(duration: 0.18), value: phase)
    }

    private func bars(color: Color, height: (Int) -> CGFloat) -> some View {
        let heights = (0..<5).map(height)
        return HStack(alignment: .center, spacing: 3) {
            ForEach(0..<5, id: \.self) { i in
                Capsule()
                    .fill(color)
                    .frame(width: 2.8, height: heights[i])
            }
        }
        .frame(width: 26, height: 15.5)
    }
}
