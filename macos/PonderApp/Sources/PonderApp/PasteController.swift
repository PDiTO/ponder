import AppKit
import ApplicationServices
import Carbon
import Foundation

/// Captures the active application and focused Accessibility target so delayed auto-paste
/// only fires when focus is positively verified on the original field or window.
@MainActor
struct FocusTarget {
    let frontmostPID: pid_t
    let focusedElement: AXUIElement?
    let focusedWindow: AXUIElement?

    static func capture() -> FocusTarget? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else {
            return nil
        }
        let element = currentFocusedElement()
        let window = element == nil ? currentFocusedWindow(pid: pid) : nil
        return FocusTarget(frontmostPID: pid, focusedElement: element, focusedWindow: window)
    }

    /// Queries only the Accessibility target needed for comparison, then rechecks the
    /// frontmost PID after the synchronous AX lookup so a focus switch mid-check is caught.
    func matchesCurrent() -> Bool {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == frontmostPID else {
            return false
        }

        let matched: Bool
        if let expectedElement = focusedElement {
            guard let currentElement = Self.currentFocusedElement() else { return false }
            matched = CFEqual(expectedElement, currentElement)
        } else if let expectedWindow = focusedWindow {
            guard let currentWindow = Self.currentFocusedWindow(pid: frontmostPID) else { return false }
            matched = CFEqual(expectedWindow, currentWindow)
        } else {
            // Neither focused element nor focused window could be verified via Accessibility;
            // treat the target as uncertain so text stays safely in History instead of mis-pasting.
            return false
        }

        guard matched else { return false }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == frontmostPID
    }

    private static func currentFocusedElement() -> AXUIElement? {
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 0.15)
        var elementRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(
            systemWide,
            kAXFocusedUIElementAttribute as CFString,
            &elementRef
        )
        guard err == .success, let elementRef, CFGetTypeID(elementRef) == AXUIElementGetTypeID() else {
            return nil
        }
        return unsafeBitCast(elementRef, to: AXUIElement.self)
    }

    private static func currentFocusedWindow(pid: pid_t) -> AXUIElement? {
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.15)
        var windowRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(
            appElement,
            kAXFocusedWindowAttribute as CFString,
            &windowRef
        )
        guard err == .success, let windowRef, CFGetTypeID(windowRef) == AXUIElementGetTypeID() else {
            return nil
        }
        return unsafeBitCast(windowRef, to: AXUIElement.self)
    }
}

@MainActor
enum PasteController {
    /// Tag stamped onto synthetic Cmd+V events so `HotkeyManager` passes them straight through.
    nonisolated static let syntheticEventTag: Int64 = 0x504E_4452

    private final class PasteTransaction {
        let originalItems: [[NSPasteboard.PasteboardType: Data]]
        var expectedChangeCount: Int
        var restoreWorkItem: DispatchWorkItem?

        init(originalItems: [[NSPasteboard.PasteboardType: Data]], expectedChangeCount: Int) {
            self.originalItems = originalItems
            self.expectedChangeCount = expectedChangeCount
        }
    }

    private static var activeTransaction: PasteTransaction?

    /// True from a synthetic paste until the previous clipboard has been put back. The pasted text
    /// is on the clipboard for that moment so the target app can read it, so nothing else of ours
    /// may write to the clipboard meanwhile.
    static var isPasteInFlight: Bool { activeTransaction != nil }

    /// Pastes text at the current cursor via Cmd+V while preserving the user's previous clipboard.
    /// When `requiredTarget` is supplied, focus is positively verified immediately before writing
    /// the pasteboard and Cmd+V is posted directly to the verified process PID.
    /// Returns `false` without altering the clipboard if the target focus no longer matches.
    @discardableResult
    static func paste(_ text: String, requiring requiredTarget: FocusTarget? = nil) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let pb = NSPasteboard.general
        let savedItems: [[NSPasteboard.PasteboardType: Data]]
        let reusedTransaction: PasteTransaction?

        if let existing = activeTransaction, pb.changeCount == existing.expectedChangeCount {
            savedItems = existing.originalItems
            reusedTransaction = existing
        } else {
            savedItems = snapshotPasteboard(pb)
            reusedTransaction = nil
        }

        // Verify focus immediately before mutating the clipboard or posting Cmd+V so
        // a focus switch during transcription or promised-data snapshotting never mis-pastes.
        if let requiredTarget, !requiredTarget.matchesCurrent() {
            return false
        }

        if let reusedTransaction {
            reusedTransaction.restoreWorkItem?.cancel()
        } else {
            activeTransaction?.restoreWorkItem?.cancel()
            activeTransaction = nil
        }

        pb.clearContents()
        pb.setString(trimmed, forType: .string)
        let writtenChangeCount = pb.changeCount

        let tx = PasteTransaction(originalItems: savedItems, expectedChangeCount: writtenChangeCount)
        activeTransaction = tx

        sendCommandV(to: requiredTarget?.frontmostPID)

        let workItem = DispatchWorkItem {
            MainActor.assumeIsolated {
                guard activeTransaction === tx else { return }
                activeTransaction = nil
                guard pb.changeCount == tx.expectedChangeCount else { return }
                pb.clearContents()
                guard !tx.originalItems.isEmpty else { return }
                let restored: [NSPasteboardItem] = tx.originalItems.compactMap { map in
                    guard !map.isEmpty else { return nil }
                    let item = NSPasteboardItem()
                    for (type, data) in map {
                        item.setData(data, forType: type)
                    }
                    return item
                }
                if !restored.isEmpty {
                    pb.writeObjects(restored)
                }
            }
        }
        tx.restoreWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: workItem)
        return true
    }

    private static func snapshotPasteboard(_ pb: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]] {
        (pb.pasteboardItems ?? []).map { item in
            var map: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    map[type] = data
                }
            }
            return map
        }
    }

    private static func sendCommandV(to pid: pid_t?) {
        let src = CGEventSource(stateID: .combinedSessionState)
        let keyDown = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true)
        keyDown?.flags = .maskCommand
        keyDown?.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)
        let keyUp = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false)
        keyUp?.flags = .maskCommand
        keyUp?.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)

        if let pid {
            keyDown?.postToPid(pid)
            keyUp?.postToPid(pid)
        } else {
            keyDown?.post(tap: .cghidEventTap)
            keyUp?.post(tap: .cghidEventTap)
        }
    }
}
