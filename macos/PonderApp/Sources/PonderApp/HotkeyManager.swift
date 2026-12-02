import ApplicationServices
import Carbon
import Foundation

final class HotkeyManager {
    enum RecordingModeState {
        case idle
        case pressedHoldOrTap(startedAt: TimeInterval)
        case toggledOn
    }

    var preset: HotkeyPreset = .rightOption {
        didSet {
            // Physical-key tracking belongs to the old preset; start clean.
            if oldValue != preset {
                modifierCurrentlyDown = false
                chordActive = false
                otherKeyPressedDuringHold = false
                consumedComboKeyDown = false
            }
        }
    }
    var pasteLastPreset: PasteLastHotkeyPreset = .shiftCommandV {
        didSet {
            if oldValue != pasteLastPreset {
                consumedPasteLastDown = false
            }
        }
    }
    /// Returns true if recording actually started; if false, HotkeyManager stays idle.
    var onStart: (() -> Bool)?
    var onStop: (() -> Void)?
    var onCancel: (() -> Void)?
    /// Returns true if a paste was performed and the key should be consumed.
    var onPasteLast: (() -> Bool)?

    private let holdThresholdSeconds: TimeInterval = 0.28
    private var state: RecordingModeState = .idle
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var modifierCurrentlyDown = false
    /// True while ⌥ and ⌘ are both physically down for the `.optionCommand` preset.
    /// Tracks the keys, not the recording, so `resetToIdle()` leaves it alone.
    private var chordActive = false
    private var otherKeyPressedDuringHold = false
    private var consumedPasteLastDown = false
    private var consumedComboKeyDown = false

    var isRunning: Bool { eventTap != nil }

    static func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }

    @discardableResult
    func start() -> Bool {
        stop()
        let mask: CGEventMask =
            (1 << CGEventType.flagsChanged.rawValue) |
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue) |
            // ⌥⌘-click (hide others) and ⌥⌘-drag are shortcuts, not dictation.
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue) |
            (1 << CGEventType.otherMouseDown.rawValue)

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let mgr = Unmanaged<HotkeyManager>.fromOpaque(refcon).takeUnretainedValue()
                return mgr.handleEvent(type: type, event: event)
            },
            userInfo: selfPtr
        ) else {
            return false
        }

        eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    func stop() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let src = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
        }
        runLoopSource = nil
        eventTap = nil
        state = .idle
        modifierCurrentlyDown = false
        chordActive = false
        otherKeyPressedDuringHold = false
        consumedPasteLastDown = false
        consumedComboKeyDown = false
    }

    func resetToIdle() {
        state = .idle
        modifierCurrentlyDown = false
        otherKeyPressedDuringHold = false
    }

    deinit {
        stop()
    }

    private func handleEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        // Never intercept or reset tracking for synthetic Cmd+V events posted by Ponder itself.
        if event.getIntegerValueField(.eventSourceUserData) == PasteController.syntheticEventTag {
            return Unmanaged.passUnretained(event)
        }

        if type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown {
            if preset == .optionCommand && chordActive {
                cancelHoldForShortcut()
            }
            return Unmanaged.passUnretained(event)
        }

        let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags

        if type == .keyUp && keyCode == kVK_ANSI_V && consumedPasteLastDown {
            consumedPasteLastDown = false
            return nil
        }

        if type == .keyDown && keyCode == kVK_ANSI_V && matchesPasteLastShortcut(flags: flags) {
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            if isRepeat {
                return consumedPasteLastDown ? nil : Unmanaged.passUnretained(event)
            }
            if case .idle = state, onPasteLast?() == true {
                consumedPasteLastDown = true
                return nil
            }
            return Unmanaged.passUnretained(event)
        }

        // Escape cancels active recording. With ⌥⌘ held it is Force Quit (⌥⌘Esc),
        // so let the chord handler cancel and pass the event through instead.
        if type == .keyDown && keyCode == kVK_Escape && !(preset == .optionCommand && chordActive) {
            switch state {
            case .pressedHoldOrTap, .toggledOn:
                state = .idle
                modifierCurrentlyDown = false
                DispatchQueue.main.async { [weak self] in self?.onCancel?() }
                return nil
            case .idle:
                break
            }
        }

        switch preset {
        case .optionCommand:
            return handleOptionCommandChord(type: type, event: event, keyCode: keyCode, flags: flags)
        case .rightOption:
            return handleModifierHotkey(
                type: type,
                event: event,
                keyCode: keyCode,
                targetKeyCode: kVK_RightOption,
                targetFlag: .maskAlternate,
                flags: flags
            )
        case .rightCommand:
            return handleModifierHotkey(
                type: type,
                event: event,
                keyCode: keyCode,
                targetKeyCode: kVK_RightCommand,
                targetFlag: .maskCommand,
                flags: flags
            )
        case .fnKey:
            return handleModifierHotkey(
                type: type,
                event: event,
                keyCode: keyCode,
                targetKeyCode: kVK_Function,
                targetFlag: .maskSecondaryFn,
                flags: flags
            )
        case .controlSpace:
            return handleComboHotkey(type: type, event: event, keyCode: keyCode, flags: flags)
        }
    }

    private func handleModifierHotkey(
        type: CGEventType,
        event: CGEvent,
        keyCode: Int,
        targetKeyCode: Int,
        targetFlag: CGEventFlags,
        flags: CGEventFlags
    ) -> Unmanaged<CGEvent>? {
        // If user presses a normal key while holding a modifier hotkey (e.g., Right Option + E),
        // cancel recording so we never interfere with normal shortcuts or accented characters.
        if type == .keyDown && modifierCurrentlyDown {
            cancelHoldForShortcut()
            return Unmanaged.passUnretained(event)
        }

        guard type == .flagsChanged, keyCode == targetKeyCode else {
            return Unmanaged.passUnretained(event)
        }

        let isDown = flags.contains(targetFlag)
        if isDown && !modifierCurrentlyDown {
            modifierCurrentlyDown = true
            otherKeyPressedDuringHold = false
            handleHotkeyDown()
        } else if !isDown && modifierCurrentlyDown {
            modifierCurrentlyDown = false
            if !otherKeyPressedDuringHold {
                handleHotkeyUp()
            }
            otherKeyPressedDuringHold = false
        }

        return Unmanaged.passUnretained(event)
    }

    /// Monologue-style ⌥⌘: either Option with either Command, nothing else held.
    /// Every event passes through untouched so ⌥⌘I, ⌥⌘V, ⌥⌘Esc keep working.
    private static let chordKeyCodes: Set<Int> = [kVK_Option, kVK_RightOption, kVK_Command, kVK_RightCommand]

    private func handleOptionCommandChord(
        type: CGEventType,
        event: CGEvent,
        keyCode: Int,
        flags: CGEventFlags
    ) -> Unmanaged<CGEvent>? {
        switch type {
        case .keyDown:
            // A real key while the chord is down means a shortcut: drop the take.
            if chordActive { cancelHoldForShortcut() }

        case .flagsChanged:
            let hasOption = flags.contains(.maskAlternate)
            let hasCommand = flags.contains(.maskCommand)
            let hasExtra = flags.contains(.maskControl) || flags.contains(.maskShift)

            if chordActive {
                if !hasOption || !hasCommand {
                    // First of the two keys released ends the chord. Releasing the
                    // second key afterwards sees chordActive == false and does nothing.
                    chordActive = false
                    if !otherKeyPressedDuringHold {
                        handleHotkeyUp()
                    }
                    otherKeyPressedDuringHold = false
                } else if hasExtra {
                    // ⌥⌘ grew into ⌃⌥⌘ or ⇧⌥⌘: another app's shortcut.
                    cancelHoldForShortcut()
                }
            } else if hasOption && hasCommand && !hasExtra && Self.chordKeyCodes.contains(keyCode) {
                // Only the ⌥ or ⌘ press that completes the chord arms it. Letting go of
                // ⇧ after ⇧⌥⌘V must not start a take.
                chordActive = true
                otherKeyPressedDuringHold = false
                handleHotkeyDown()
            }

        default:
            break
        }
        return Unmanaged.passUnretained(event)
    }

    /// Another key or click arrived while the hotkey was held: it was a shortcut,
    /// so cancel a hold-or-tap take. A toggled-on take is left running.
    private func cancelHoldForShortcut() {
        guard !otherKeyPressedDuringHold else { return }
        otherKeyPressedDuringHold = true
        if case .pressedHoldOrTap = state {
            state = .idle
            DispatchQueue.main.async { [weak self] in self?.onCancel?() }
        }
    }

    private func handleComboHotkey(
        type: CGEventType,
        event: CGEvent,
        keyCode: Int,
        flags: CGEventFlags
    ) -> Unmanaged<CGEvent>? {
        let isSpace = keyCode == kVK_Space
        let exactCtrl = flags.intersection([.maskControl, .maskCommand, .maskAlternate, .maskShift]) == .maskControl
        if type == .keyDown && isSpace && exactCtrl {
            if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 {
                return consumedComboKeyDown ? nil : Unmanaged.passUnretained(event)
            }
            if handleHotkeyDown() {
                consumedComboKeyDown = true
                return nil
            }
            return Unmanaged.passUnretained(event)
        }
        if type == .keyUp && isSpace && consumedComboKeyDown {
            consumedComboKeyDown = false
            if case .pressedHoldOrTap = state {
                handleHotkeyUp()
            }
            return nil
        }
        return Unmanaged.passUnretained(event)
    }

    private func matchesPasteLastShortcut(flags: CGEventFlags) -> Bool {
        let relevant: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]
        let active = flags.intersection(relevant)
        switch pasteLastPreset {
        case .controlCommandV:
            return active == [.maskControl, .maskCommand]
        case .optionShiftV:
            return active == [.maskAlternate, .maskShift]
        case .shiftCommandV:
            return active == [.maskShift, .maskCommand]
        case .off:
            return false
        }
    }

    @discardableResult
    private func handleHotkeyDown() -> Bool {
        switch state {
        case .idle:
            // CGEventTap runs on CFRunLoopGetMain; confirm synchronously so rejected starts never arm state.
            if onStart?() == true {
                state = .pressedHoldOrTap(startedAt: ProcessInfo.processInfo.systemUptime)
                return true
            }
            return false
        case .toggledOn:
            // Second tap stops toggle-mode recording immediately.
            state = .idle
            DispatchQueue.main.async { [weak self] in self?.onStop?() }
            return true
        case .pressedHoldOrTap:
            return false
        }
    }

    private func handleHotkeyUp() {
        guard case let .pressedHoldOrTap(startedAt) = state else { return }
        let held = ProcessInfo.processInfo.systemUptime - startedAt
        if held >= holdThresholdSeconds {
            // Held >= 280ms -> hold-to-talk release stops and transcribes.
            state = .idle
            DispatchQueue.main.async { [weak self] in self?.onStop?() }
        } else {
            // Quick tap < 280ms -> stay recording in tap-to-toggle mode.
            state = .toggledOn
        }
    }
}
