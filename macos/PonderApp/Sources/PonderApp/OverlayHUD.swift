import AppKit
import SwiftUI

enum HUDState: Equatable {
    case hidden
    case listening
    case transcribing(String)
    case done(totalMs: Int)
    case notice(String)
    case error(String)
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
@MainActor
final class OverlayHUDController {
    private static let panelWidth: CGFloat = 360
    private static let panelHeight: CGFloat = 76

    private let model = HUDViewModel()
    private var panel: NSPanel?
    private var hideTask: Task<Void, Never>?

    init() {}

    /// Call asynchronously after App launch (never inside @StateObject init) to pre-warm the panel.
    func warmUp() {
        ensurePanel()
    }

    func update(_ state: HUDState) {
        hideTask?.cancel()
        hideTask = nil

        if state == .hidden {
            hideAnimated()
            return
        }

        ensurePanel()
        if state != .listening {
            model.level = 0
        }
        positionOnActiveScreen()
        panel?.orderFrontRegardless()
        model.state = state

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

    func updateLevel(_ rawLevel: Float) {
        guard model.state == .listening else { return }
        let target = min(1.0, max(0.0, rawLevel))
        model.level = target > model.level
            ? model.level * 0.35 + target * 0.65
            : model.level * 0.72 + target * 0.28
    }

    private func hideAnimated() {
        model.level = 0
        model.state = .hidden
        // Keep the panel visible long enough for the SwiftUI opacity/scale exit transition to finish.
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(240))
            guard let self, !Task.isCancelled, self.model.state == .hidden else { return }
            self.panel?.orderOut(nil)
        }
    }

    private func scheduleHide(after seconds: Double) {
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.hideAnimated()
        }
    }

    private func ensurePanel() {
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
        p.level = .floating
        p.ignoresMouseEvents = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

        let view = NSHostingView(rootView: HUDContentView(model: model))
        view.sizingOptions = []
        p.contentView = view
        panel = p
    }

    private func positionOnActiveScreen() {
        guard let panel else { return }
        let mouseScreen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
        let screen = mouseScreen ?? NSScreen.main
        guard let frame = screen?.visibleFrame else { return }
        let x = frame.midX - Self.panelWidth / 2
        let y = frame.minY + 9
        let target = NSRect(x: x, y: y, width: Self.panelWidth, height: Self.panelHeight)
        if panel.frame != target {
            panel.setFrame(target, display: false)
        }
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
        case .hidden, .notice, .error: return nil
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
        }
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
