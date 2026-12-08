import AppKit
import Combine
import SwiftUI

/// Borderless, key-capable transparent panel for the menu bar popover.
private final class PopoverPanel: NSPanel {
    var onEscape: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }

    /// ⌘W from the main menu dismisses the popover like Escape (borderless panels have no close button).
    override func performClose(_ sender: Any?) {
        onEscape?()
    }

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(performClose(_:)) { return true }
        return super.validateMenuItem(menuItem)
    }
}

/// Hosting view that notifies the controller whenever SwiftUI's intrinsic height changes
/// so the panel stays pinned to the menu bar and refreshes its rounded shadow.
private final class PopoverHostingView<Content: View>: NSHostingView<Content> {
    var onIntrinsicSizeChange: ((NSSize) -> Void)?
    private var lastReportedSize: NSSize = .zero

    override func layout() {
        super.layout()
        let size = fittingSize
        guard size.width > 0, size.height > 0 else { return }
        if abs(size.width - lastReportedSize.width) > 0.5 || abs(size.height - lastReportedSize.height) > 0.5 {
            lastReportedSize = size
            onIntrinsicSizeChange?(size)
        }
    }
}

/// Lies over the status button and takes audio or video files dropped on the menu bar icon.
/// Clicks must reach the button exactly as before, so for a mouse press or release it reports no
/// hit and AppKit delivers the click to the button underneath. Only drags stop here.
private final class StatusItemDropView: NSView {
    var onDrop: (([URL]) -> Void)?
    var onTargeted: ((Bool) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // `currentEvent` is the click being delivered. A stale one (from an earlier click) must
        // not hide this view from a drag that arrives later, hence the age check.
        if let event = NSApp.currentEvent, Self.clickTypes.contains(event.type),
           ProcessInfo.processInfo.systemUptime - event.timestamp < 1 {
            return nil
        }
        return super.hitTest(point)
    }

    private static let clickTypes: Set<NSEvent.EventType> = [
        .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp,
    ]

    // If a click does land here anyway, NSView passes it up the responder chain to the button.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func fileURLs(_ info: NSDraggingInfo) -> [URL] {
        let urls = info.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL]
        return urls ?? []
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard !fileURLs(sender).isEmpty else { return [] }
        onTargeted?(true)
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        fileURLs(sender).isEmpty ? [] : .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        onTargeted?(false)
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        onTargeted?(false)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = fileURLs(sender)
        onTargeted?(false)
        guard !urls.isEmpty else { return false }
        onDrop?(urls)
        return true
    }
}

/// Owns the `NSStatusItem`, the edge-to-edge rounded Kakeibo popover panel, and the Settings window.
/// Replaces SwiftUI's `MenuBarExtra(.window)`, which adds translucent top/bottom bands on macOS 27.
@MainActor
final class MenuBarController: NSObject, NSWindowDelegate {
    /// Lets the HUD's diagnostics report whether Settings is open without holding a reference to it.
    static let settingsWindowIdentifier = NSUserInterfaceItemIdentifier("PonderSettingsWindow")

    private let app: AppController
    private let statusItem: NSStatusItem
    private var popoverPanel: PopoverPanel?
    private var popoverHostingView: PopoverHostingView<MenuBarPopover>?
    private var settingsWindow: NSWindow?

    private var globalClickMonitor: Any?
    private var localEventMonitor: Any?
    private var spaceObserver: Any?
    private var cancellables: Set<AnyCancellable> = []

    private var lastVisualState: MenuBarVisualState?
    private var lastAccessibilityLabel: String?
    private var anchorButtonFrame: NSRect = .zero
    private var anchorScreenVisibleFrame: NSRect = .zero
    /// When a dismiss monitor last closed the popover; guards the status item's own mouse-down from reopening it.
    private var lastMonitorDismissal: TimeInterval = 0

    init(app: AppController) {
        self.app = app
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()

        if let button = statusItem.button {
            button.target = self
            button.action = #selector(togglePopover(_:))
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])
            installDropTarget(on: button)
        }

        updateStatusButton()

        app.objectWillChange
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.updateStatusButton()
                    }
                }
            }
            .store(in: &cancellables)
    }

    /// Files dropped on the icon are transcribed. The icon highlights while a file is over it.
    private func installDropTarget(on button: NSStatusBarButton) {
        let dropView = StatusItemDropView(frame: button.bounds)
        dropView.autoresizingMask = [.width, .height]
        dropView.onDrop = { [weak self] urls in
            self?.app.transcribeFiles(urls)
        }
        dropView.onTargeted = { [weak self] targeted in
            guard let self else { return }
            self.statusItem.button?.highlight(targeted || self.popoverPanel?.isVisible == true)
        }
        button.addSubview(dropView)
    }

    func shutdown() {
        closePopover()
        if let spaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver)
            self.spaceObserver = nil
        }
    }

    private func updateStatusButton() {
        let state = app.menuBarVisualState
        let label = app.menuBarAccessibilityLabel
        guard let button = statusItem.button else { return }
        if state != lastVisualState {
            lastVisualState = state
            button.image = MenuBarIcon.image(for: state)
            button.imagePosition = .imageOnly
        }
        if label != lastAccessibilityLabel {
            lastAccessibilityLabel = label
            button.setAccessibilityLabel(label)
        }
    }

    @objc private func togglePopover(_ sender: Any?) {
        if popoverPanel?.isVisible == true {
            closePopover()
        } else if ProcessInfo.processInfo.systemUptime - lastMonitorDismissal < 0.3 {
            // The same click already closed the popover through a dismiss monitor; don't reopen it.
            return
        } else {
            openPopover()
        }
    }

    /// Window-independent hit test: on macOS 26+ the status button's events don't reliably carry
    /// `statusItem.button?.window`, so compare the pointer against the button's screen frame.
    private func isPointerOnStatusItem() -> Bool {
        guard let button = statusItem.button, let window = button.window else { return false }
        let frame = window.convertToScreen(button.convert(button.bounds, to: nil))
        return frame.insetBy(dx: -2, dy: -2).contains(NSEvent.mouseLocation)
    }

    private func dismissFromMonitor() {
        guard popoverPanel?.isVisible == true else { return }
        lastMonitorDismissal = ProcessInfo.processInfo.systemUptime
        closePopover()
    }

    func openPopover() {
        guard let button = statusItem.button, let buttonWindow = button.window else { return }
        ensurePopoverPanel()
        guard let panel = popoverPanel, let hosting = popoverHostingView else { return }

        app.refreshPermissions(prompt: false)
        app.refreshAudioDevices()

        let buttonRectInWindow = button.convert(button.bounds, to: nil)
        anchorButtonFrame = buttonWindow.convertToScreen(buttonRectInWindow)
        let screen = buttonWindow.screen ?? NSScreen.main ?? NSScreen.screens.first
        anchorScreenVisibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        hosting.layoutSubtreeIfNeeded()
        positionPopover(size: hosting.fittingSize)

        panel.displayIfNeeded()
        panel.orderFrontRegardless()
        panel.makeKey()
        panel.invalidateShadow()
        DispatchQueue.main.async { [weak self] in
            guard let self, let panel = self.popoverPanel, panel.isVisible else { return }
            self.statusItem.button?.highlight(true)
            // SwiftUI may finish its first draw after ordering front; recompute the rounded shadow.
            panel.invalidateShadow()
        }

        installDismissMonitors()
    }

    func closePopover() {
        removeDismissMonitors()
        popoverPanel?.orderOut(nil)
        statusItem.button?.highlight(false)
    }

    func openSettings() {
        closePopover()
        if settingsWindow == nil {
            let hostingController = NSHostingController(rootView: SettingsView(app: app))
            // Only the SwiftUI minimum constrains the window; the ideal size must not pin it.
            hostingController.sizingOptions = [.minSize]
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 740, height: 560),
                // No `.fullSizeContentView`: SwiftPM links Ponder with `sdk 14.0` in its build
                // version, so macOS 26+ gives it the legacy title bar, and there a full-size
                // SwiftUI hosting view covers the traffic lights completely (verified with
                // WindowServer captures). Keeping the content below the title bar makes that
                // impossible; the transparent title bar shows the paper window background instead.
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.contentViewController = hostingController
            window.identifier = Self.settingsWindowIdentifier
            window.title = "Ponder Settings"
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.titlebarSeparatorStyle = .none
            // An empty unified toolbar gives the traffic lights standard macOS insets (~19×18 pt)
            // instead of the cramped 9×6 pt legacy titlebar corner.
            let toolbar = NSToolbar(identifier: "PonderSettingsToolbar")
            toolbar.allowsUserCustomization = false
            toolbar.displayMode = .iconOnly
            window.toolbar = toolbar
            window.toolbarStyle = .unified
            window.backgroundColor = Theme.paperNSColor
            window.minSize = NSSize(width: 700, height: 520)
            window.setContentSize(NSSize(width: 740, height: 560))
            window.isReleasedWhenClosed = false
            window.isRestorable = false
            window.tabbingMode = .disallowed
            window.collectionBehavior = [.fullScreenNone]
            window.delegate = self
            // Center first; the autosave name then restores the last frame when one was saved.
            window.center()
            window.setFrameAutosaveName("PonderSettingsWindow")
            settingsWindow = window
        }

        // An accessory (LSUIElement) app is not reliably granted focus by macOS 14+ cooperative
        // activation, so Settings used to open in the inactive state. Tahoe draws inactive traffic
        // lights as pale grey discs (~#ECEDF1) that vanish against the #F2F2F7 paper title strip.
        // While Settings is open, Ponder runs as a regular app: it activates, the red/yellow/green
        // lights render, and the Dock icon, ⌘-Tab and the Window ▸ Close (⌘W) menu all work.
        // `windowWillClose` returns Ponder to a pure menu bar app. The dictation HUD does not depend
        // on the policy: it is a nonactivating NSPanel, which may join other apps' full-screen Spaces
        // either way, and it checks and logs its own visibility (see `OverlayHUDController`).
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        NSApp.activate()
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    /// Dock-icon clicks while Settings is open (or minimized) bring it back; a relaunch from
    /// Finder or Spotlight with nothing on screen shows the popover. Never opens a window on its own.
    func handleReopen(hasVisibleWindows: Bool) {
        if let window = settingsWindow, window.isVisible || window.isMiniaturized {
            openSettings()
        } else if !hasVisibleWindows {
            openPopover()
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === settingsWindow else { return }
        NSApp.setActivationPolicy(.accessory)
    }

    private func ensurePopoverPanel() {
        guard popoverPanel == nil else { return }

        let panel = PopoverPanel(
            contentRect: NSRect(x: 0, y: 0, width: 324, height: 320),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.collectionBehavior = [.transient, .moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.isRestorable = false
        panel.animationBehavior = .none
        panel.onEscape = { [weak self] in
            self?.closePopover()
        }

        let root = MenuBarPopover(
            app: app,
            onOpenSettings: { [weak self] in self?.openSettings() },
            onClose: { [weak self] in self?.closePopover() }
        )
        let hosting = PopoverHostingView(rootView: root)
        hosting.sizingOptions = [.intrinsicContentSize]
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        hosting.onIntrinsicSizeChange = { [weak self] newSize in
            guard let self, self.popoverPanel?.isVisible == true else { return }
            self.positionPopover(size: newSize)
        }
        panel.contentView = hosting

        popoverPanel = panel
        popoverHostingView = hosting
    }

    private func positionPopover(size: NSSize) {
        guard let panel = popoverPanel else { return }
        let width = max(324, ceil(size.width))
        let height = max(120, ceil(size.height))
        let visible = anchorScreenVisibleFrame

        let idealX = anchorButtonFrame.midX - width / 2
        let clampedX = min(max(idealX, visible.minX + 8), visible.maxX - width - 8)
        // Keep the top edge pinned 6 pt below the status item; only the bottom moves as content grows.
        let topY = min(anchorButtonFrame.minY - 6, visible.maxY - 6)
        let y = topY - height

        let target = NSRect(x: round(clampedX), y: round(y), width: width, height: height)
        if panel.frame != target {
            panel.setFrame(target, display: true)
            panel.invalidateShadow()
        }
    }

    private func installDismissMonitors() {
        removeDismissMonitors()

        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isPointerOnStatusItem() else { return }
                self.dismissFromMonitor()
            }
        }

        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            guard let self, let panel = self.popoverPanel, panel.isVisible else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 { // Escape
                    self.closePopover()
                    return nil
                }
                return event
            }
            if event.window === panel { return event }
            if event.window === self.statusItem.button?.window || self.isPointerOnStatusItem() { return event }
            if let win = event.window, win.level.rawValue >= NSWindow.Level.popUpMenu.rawValue {
                return event
            }
            self.dismissFromMonitor()
            return event
        }

        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.closePopover()
            }
        }
    }

    private func removeDismissMonitors() {
        if let globalClickMonitor {
            NSEvent.removeMonitor(globalClickMonitor)
            self.globalClickMonitor = nil
        }
        if let localEventMonitor {
            NSEvent.removeMonitor(localEventMonitor)
            self.localEventMonitor = nil
        }
        if let spaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver)
            self.spaceObserver = nil
        }
    }
}
