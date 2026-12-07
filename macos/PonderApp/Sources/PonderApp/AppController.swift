import AppKit
import AVFoundation
import Combine
import CoreAudio
import Foundation
import ServiceManagement

enum CapturePhase: Equatable {
    case idle
    case recording
    case stopping
    case transcribing
}

@MainActor
final class AppController: ObservableObject {
    /// Empty by default so fresh installs work client-only in Local mode until a server is configured.
    static let defaultServerURL = ""
    static let serverURLPlaceholder = "http://gpu-host.tailnet.ts.net:8765"

    @Published var backendMode: BackendMode {
        didSet {
            UserDefaults.standard.set(backendMode.rawValue, forKey: "ponder.backendMode")
            if backendMode == .network {
                localModels.stopHelper()
                if oldValue != .network, !serverURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Task { [weak self] in await self?.testEndpointAndSync() }
                }
            }
        }
    }
    @Published var serverURL: String {
        didSet {
            UserDefaults.standard.set(serverURL, forKey: "ponder.serverURL")
            if serverURL != oldValue {
                endpointGeneration &+= 1
                endpointStatus = .unknown
                vocabStore.setActiveEndpoint(client.normalizeBaseURL(serverURL))
            }
        }
    }
    @Published var autoFallbackToLocal: Bool {
        didSet {
            UserDefaults.standard.set(autoFallbackToLocal, forKey: "ponder.autoFallback")
        }
    }
    @Published var cleanupMode: CleanupMode {
        didSet {
            UserDefaults.standard.set(cleanupMode.rawValue, forKey: "ponder.cleanupMode")
        }
    }
    @Published var hotkeyPreset: HotkeyPreset {
        didSet {
            UserDefaults.standard.set(hotkeyPreset.rawValue, forKey: "ponder.hotkeyPreset")
            hotkey.preset = hotkeyPreset
        }
    }
    @Published var pasteLastHotkeyPreset: PasteLastHotkeyPreset {
        didSet {
            UserDefaults.standard.set(pasteLastHotkeyPreset.rawValue, forKey: "ponder.pasteLastHotkeyPreset")
            hotkey.pasteLastPreset = pasteLastHotkeyPreset
        }
    }
    @Published var inputDeviceUID: String {
        didSet {
            UserDefaults.standard.set(inputDeviceUID, forKey: "ponder.inputDeviceUID")
            audio.prepare(preferredDeviceUID: inputDeviceUID)
        }
    }
    @Published var playSounds: Bool {
        didSet { UserDefaults.standard.set(playSounds, forKey: "ponder.playSounds") }
    }
    /// Saves the audio of each successful dictation next to its transcript for 7 days.
    /// Turning it off stops new audio; what is already saved stays until it expires or is deleted.
    @Published var keepAudio: Bool {
        didSet { UserDefaults.standard.set(keepAudio, forKey: "ponder.keepAudio") }
    }
    @Published var showOverlayHUD: Bool {
        didSet {
            UserDefaults.standard.set(showOverlayHUD, forKey: "ponder.showOverlayHUD")
            if !showOverlayHUD {
                hud.update(.hidden)
            }
        }
    }

    @Published var endpointStatus: EndpointStatus = .unknown
    @Published private(set) var capturePhase: CapturePhase = .idle
    @Published var accessibilityGranted = false
    @Published var microphoneGranted = false
    @Published private(set) var launchAtLogin = false
    @Published private(set) var launchAtLoginRequiresApproval = false
    @Published private(set) var launchAtLoginError: String?
    @Published var inputDevices: [AudioDeviceInfo] = []
    @Published var lastError: String?
    /// Shown when the user picks Local before the Core ML model is on disk.
    @Published var showLocalDownloadPrompt = false
    @Published private(set) var switchToLocalWhenInstalled = false

    private var activeTakeID: UInt64 = 0
    private var endpointGeneration: UInt64 = 0
    private var healthCheckGeneration: UInt64 = 0
    private var permissionPollGeneration: UInt64 = 0
    private var permissionPollTask: Task<Void, Never>?
    nonisolated(unsafe) private var deviceListenerBlock: AudioObjectPropertyListenerBlock?
    nonisolated(unsafe) private var defaultInputListenerBlock: AudioObjectPropertyListenerBlock?

    var isRecording: Bool { capturePhase == .recording }
    var isTranscribing: Bool { capturePhase == .stopping || capturePhase == .transcribing }

    let localModels = LocalModelManager()
    let vocabStore = VocabStore()
    let historyStore = HistoryStore()

    var history: [TranscriptEntry] { historyStore.entries }
    var failedRecordings: [FailedRecording] { historyStore.failedRecordings }

    private let client = TranscriptionClient()
    private let audio = AudioRecorder()
    private let sounds = SoundFeedback()
    private let hotkey = HotkeyManager()
    private let hud = OverlayHUDController()
    private var cancellables: Set<AnyCancellable> = []

    init() {
        let ud = UserDefaults.standard
        let storedURL = ud.string(forKey: "ponder.serverURL") ?? Self.defaultServerURL
        serverURL = storedURL
        if let savedMode = BackendMode(rawValue: ud.string(forKey: "ponder.backendMode") ?? "") {
            backendMode = savedMode
        } else {
            backendMode = storedURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .local : .network
        }
        autoFallbackToLocal = ud.object(forKey: "ponder.autoFallback") as? Bool ?? true
        cleanupMode = CleanupMode(rawValue: ud.string(forKey: "ponder.cleanupMode") ?? "") ?? .fast
        hotkeyPreset = HotkeyPreset(rawValue: ud.string(forKey: "ponder.hotkeyPreset") ?? "") ?? .optionCommand
        pasteLastHotkeyPreset = PasteLastHotkeyPreset(rawValue: ud.string(forKey: "ponder.pasteLastHotkeyPreset") ?? "") ?? .shiftCommandV
        inputDeviceUID = ud.string(forKey: "ponder.inputDeviceUID") ?? ""
        playSounds = ud.object(forKey: "ponder.playSounds") as? Bool ?? true
        showOverlayHUD = ud.object(forKey: "ponder.showOverlayHUD") as? Bool ?? true
        keepAudio = ud.object(forKey: "ponder.keepAudio") as? Bool ?? true

        vocabStore.setActiveEndpoint(client.normalizeBaseURL(serverURL))

        localModels.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        vocabStore.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        historyStore.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        localModels.onDownloadFinished = { [weak self] installed in
            guard let self else { return }
            if installed && self.switchToLocalWhenInstalled {
                self.switchToLocalWhenInstalled = false
                self.showLocalDownloadPrompt = false
                self.backendMode = .local
            } else {
                self.switchToLocalWhenInstalled = false
            }
        }
        localModels.onRemovalFinished = { [weak self] removed in
            guard let self, removed else { return }
            if self.backendMode == .local {
                self.backendMode = .network
            }
        }

        hotkey.preset = hotkeyPreset
        hotkey.pasteLastPreset = pasteLastHotkeyPreset
        hotkey.onStart = { [weak self] in self?.beginRecording() ?? false }
        hotkey.onStop = { [weak self] in self?.finishRecording() }
        hotkey.onCancel = { [weak self] in self?.cancelRecording() }
        hotkey.onPasteLast = { [weak self] in self?.pasteLastTranscript() ?? false }
        audio.onLevel = { [weak self] level in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.hud.updateLevel(level)
                }
            }
        }

        refreshPermissions(prompt: false)
        configureDefaultLaunchAtLoginIfNeeded()
        refreshLaunchAtLogin()
        refreshAudioDevices()
        installAudioDeviceListener()
        localModels.refreshStatus()

        if microphoneGranted {
            audio.prepare(preferredDeviceUID: inputDeviceUID)
        }
        if accessibilityGranted {
            hotkey.start()
        }

        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshPermissions(prompt: false)
                self?.refreshLaunchAtLogin()
            }
        }

        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // Runs synchronously on the main thread right before exit; do not defer to a Task.
            MainActor.assumeIsolated {
                self?.sounds.shutdown()
                self?.historyStore.flushPendingWrites()
                self?.localModels.stopHelper()
                self?.localModels.cancelDownload()
            }
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshPermissions(prompt: false)
                self?.refreshAudioDevices()
                self?.historyStore.pruneExpired()
                self?.historyStore.reconcileAudioFiles()
                if self?.microphoneGranted == true {
                    self?.audio.prepare(preferredDeviceUID: self?.inputDeviceUID ?? "")
                }
                await self?.testEndpointAndSync()
            }
        }

        Task {
            self.hud.warmUp()
            await testEndpointAndSync()
        }
    }

    deinit {
        if let block = deviceListenerBlock {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDevices,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &addr,
                DispatchQueue.main,
                block
            )
        }
        if let block = defaultInputListenerBlock {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultInputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &addr,
                DispatchQueue.main,
                block
            )
        }
    }

    private func installAudioDeviceListener() {
        let onDeviceChange: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.refreshAudioDevices()
                if self.microphoneGranted {
                    self.audio.prepare(preferredDeviceUID: self.inputDeviceUID)
                }
            }
        }
        var devicesAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &devicesAddr,
            DispatchQueue.main,
            onDeviceChange
        ) == noErr {
            deviceListenerBlock = onDeviceChange
        }

        let onDefaultInputChange: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self, self.microphoneGranted else { return }
                self.audio.prepare(preferredDeviceUID: self.inputDeviceUID)
            }
        }
        var defaultInputAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultInputAddr,
            DispatchQueue.main,
            onDefaultInputChange
        ) == noErr {
            defaultInputListenerBlock = onDefaultInputChange
        }
    }

    func refreshPermissions(prompt: Bool) {
        let hadMic = microphoneGranted

        let nowAccessible = HotkeyManager.isAccessibilityTrusted(prompt: prompt)
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        let nowMic = (micStatus == .authorized)

        if accessibilityGranted != nowAccessible {
            accessibilityGranted = nowAccessible
        }
        if microphoneGranted != nowMic {
            microphoneGranted = nowMic
        }

        if nowAccessible && !hotkey.isRunning {
            hotkey.start()
        } else if !nowAccessible && hotkey.isRunning {
            hotkey.stop()
        }
        if nowMic && !hadMic {
            audio.prepare(preferredDeviceUID: inputDeviceUID)
        }

        if prompt && micStatus == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                Task { @MainActor in
                    guard let self else { return }
                    if self.microphoneGranted != granted {
                        self.microphoneGranted = granted
                    }
                    if granted {
                        self.audio.prepare(preferredDeviceUID: self.inputDeviceUID)
                    }
                    self.updatePermissionPolling()
                }
            }
        }

        updatePermissionPolling()
    }

    private func updatePermissionPolling() {
        if accessibilityGranted && microphoneGranted {
            permissionPollGeneration &+= 1
            permissionPollTask?.cancel()
            permissionPollTask = nil
            return
        }
        guard permissionPollTask == nil else { return }
        permissionPollGeneration &+= 1
        let generation = permissionPollGeneration
        permissionPollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(800))
                guard let self, !Task.isCancelled else { break }
                self.refreshPermissions(prompt: false)
                if self.accessibilityGranted && self.microphoneGranted {
                    break
                }
            }
            await MainActor.run { [weak self] in
                guard let self, self.permissionPollGeneration == generation else { return }
                self.permissionPollTask = nil
            }
        }
    }

    func openAccessibilitySettings() {
        _ = HotkeyManager.isAccessibilityTrusted(prompt: true)
        updatePermissionPolling()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func openMicrophoneSettings() {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                Task { @MainActor in
                    guard let self else { return }
                    if self.microphoneGranted != granted {
                        self.microphoneGranted = granted
                    }
                    if granted {
                        self.audio.prepare(preferredDeviceUID: self.inputDeviceUID)
                    }
                    self.updatePermissionPolling()
                }
            }
            return
        }
        updatePermissionPolling()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Open at login

    private func configureDefaultLaunchAtLoginIfNeeded() {
        let key = "ponder.didConfigureLaunchAtLogin"
        let ud = UserDefaults.standard
        guard !ud.bool(forKey: key) else { return }
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        if SMAppService.mainApp.status == .notRegistered {
            do {
                try SMAppService.mainApp.register()
                ud.set(true, forKey: key)
            } catch {
                // Leave unset so moving the app to /Applications and relaunching can retry once.
            }
        } else {
            ud.set(true, forKey: key)
        }
    }

    func refreshLaunchAtLogin() {
        switch SMAppService.mainApp.status {
        case .enabled:
            launchAtLogin = true
            launchAtLoginRequiresApproval = false
        case .requiresApproval:
            launchAtLogin = true
            launchAtLoginRequiresApproval = true
        case .notRegistered, .notFound:
            launchAtLogin = false
            launchAtLoginRequiresApproval = false
        @unknown default:
            launchAtLogin = false
            launchAtLoginRequiresApproval = false
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        launchAtLoginError = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            launchAtLoginError = error.localizedDescription
        }
        refreshLaunchAtLogin()
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    func refreshAudioDevices() {
        let devices = AudioRecorder.listInputDevices()
        if inputDevices != devices {
            inputDevices = devices
        }
    }

    func testEndpointAndSync() async {
        let targetString = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetString.isEmpty else {
            endpointStatus = .unknown
            return
        }
        healthCheckGeneration &+= 1
        let generation = healthCheckGeneration
        let epGen = endpointGeneration
        let rawString = serverURL
        endpointStatus = .checking
        let status = await client.checkHealth(urlString: targetString)
        // Ignore stale probe results if the URL changed or a newer probe started.
        guard endpointGeneration == epGen, serverURL == rawString, healthCheckGeneration == generation else { return }
        endpointStatus = status
        if case .connected = status, let base = client.normalizeBaseURL(targetString) {
            await vocabStore.syncFromServer(
                client: client,
                baseURL: base,
                localURLProvider: { [weak self] in
                    self?.localModels.helperPort.flatMap { URL(string: "http://127.0.0.1:\($0)") }
                }
            )
        }
    }

    func saveVocabChanges() {
        let remoteURL = endpointStatus.isHealthy ? client.normalizeBaseURL(serverURL) : nil
        let expectServerSync: Bool
        if backendMode == .network, case .error = endpointStatus {
            expectServerSync = true
        } else {
            expectServerSync = false
        }
        vocabStore.enqueuePushEverywhere(
            client: client,
            serverURL: remoteURL,
            localURLProvider: { [weak self] in
                self?.localModels.helperPort.flatMap { URL(string: "http://127.0.0.1:\($0)") }
            },
            expectServerSync: expectServerSync
        )
    }

    @discardableResult
    func beginRecording() -> Bool {
        guard capturePhase == .idle else { return false }
        if !microphoneGranted {
            refreshPermissions(prompt: true)
            showHUDError("Microphone permission required")
            return false
        }

        activeTakeID &+= 1
        let takeID = activeTakeID
        capturePhase = .recording
        lastError = nil

        // Launch mic capture and start chime immediately on their user-interactive queues
        // before main-thread HUD presentation so key-down -> capture & audio stays minimal.
        audio.startAsync(preferredDeviceUID: inputDeviceUID) { [weak self] error in
            Task { @MainActor in
                guard let self, self.capturePhase == .recording, self.activeTakeID == takeID else { return }
                self.capturePhase = .idle
                self.hotkey.resetToIdle()
                if self.playSounds { self.sounds.playError() }
                self.lastError = error.localizedDescription
                self.showHUDError("Mic start failed")
            }
        }
        if playSounds { sounds.playStart() }
        if showOverlayHUD { hud.update(.listening) }
        // After mic, chime and HUD so it never delays them. If the server freed its GPU memory
        // while idle, it reloads the model (~1 s) while the user is still speaking.
        if backendMode == .network, let base = client.normalizeBaseURL(serverURL) {
            let client = self.client
            Task { await client.warm(baseURL: base) }
        }
        return true
    }

    func cancelRecording() {
        guard capturePhase == .recording else { return }
        activeTakeID &+= 1
        capturePhase = .idle
        hotkey.resetToIdle()
        hud.update(.hidden)
        if playSounds { sounds.playStop() }
        audio.cancel()
    }

    func finishRecording() {
        guard capturePhase == .recording else { return }
        let takeID = activeTakeID
        let focusTarget = FocusTarget.capture()
        capturePhase = .stopping
        if playSounds { sounds.playStop() }

        let initialVia = backendMode == .network ? "network" : "local"
        audio.stopAsync { [weak self] pcm16 in
            Task { @MainActor in
                guard let self, self.capturePhase == .stopping, self.activeTakeID == takeID else { return }
                // Ignore ultra-short accidental taps (< 180ms at 16kHz * 2 bytes).
                if pcm16.count < (16_000 * 2 * 180) / 1000 {
                    self.capturePhase = .idle
                    self.hud.update(.hidden)
                    return
                }
                self.capturePhase = .transcribing
                if self.showOverlayHUD { self.hud.update(.transcribing(initialVia)) }
                await self.transcribeAndPaste(
                    pcm16: pcm16,
                    failedItem: nil,
                    shouldPaste: true,
                    focusTarget: focusTarget
                )
            }
        }
    }

    func retryFailedRecording(_ item: FailedRecording) {
        guard capturePhase == .idle else { return }
        let pcm16: Data
        switch historyStore.loadFailedAudio(item) {
        case .loaded(let data):
            pcm16 = data
        case .missing:
            historyStore.removeFailed(item)
            showHUDError("Saved audio clip is missing")
            return
        case .readError(let message):
            // Keep the clip intact on transient I/O errors so the user can retry later.
            historyStore.updateFailedError(item, errorMessage: "Could not read clip: \(message)")
            showHUDError("Could not read saved clip")
            return
        }
        capturePhase = .transcribing
        let initialVia = backendMode == .network ? "network" : "local"
        if showOverlayHUD { hud.update(.transcribing(initialVia)) }

        Task {
            await transcribeAndPaste(
                pcm16: pcm16,
                failedItem: item,
                shouldPaste: false,
                focusTarget: nil
            )
        }
    }

    func dismissFailedRecording(_ item: FailedRecording) {
        historyStore.removeFailed(item)
    }

    func clearHistory() {
        historyStore.clearHistory()
    }

    var savedAudioBytes: Int { historyStore.totalAudioBytes }

    func deleteSavedAudio() {
        historyStore.deleteAllAudio()
    }

    func revealAudio(for entry: TranscriptEntry) {
        guard let url = historyStore.audioURL(for: entry) else { return }
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            // Deleted outside Ponder: drop the stale reference so the row stops offering it.
            historyStore.reconcileAudioFiles()
        }
    }

    func revealRecordingsFolder() {
        let dir = historyStore.recordingsDir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([dir])
    }

    private func safeMs(_ value: Double) -> Int {
        guard value.isFinite else { return 0 }
        let clamped = max(0, min(value, Double(Int.max / 2)))
        return Int(clamped.rounded())
    }

    private func transcribeAndPaste(
        pcm16: Data,
        failedItem: FailedRecording?,
        shouldPaste: Bool,
        focusTarget: FocusTarget?
    ) async {
        defer { capturePhase = .idle }
        let start = CFAbsoluteTimeGetCurrent()

        do {
            let (resp, usedBackend, cleanup) = try await dispatchTranscription(pcm16: pcm16)
            let totalMs = safeMs((CFAbsoluteTimeGetCurrent() - start) * 1000.0)

            if resp.skipped_silence || resp.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if let failedItem {
                    historyStore.updateFailedError(failedItem, errorMessage: "No speech detected in clip")
                    showHUDError("No speech detected")
                } else {
                    hud.update(.hidden)
                }
                return
            }

            // Paste first. History, audio and every other disk write wait until the text has landed,
            // so nothing added here can delay it.
            let pasted: Bool
            if shouldPaste {
                if let focusTarget {
                    pasted = PasteController.paste(resp.text, requiring: focusTarget)
                } else {
                    pasted = false
                }
            } else {
                copyToPasteboard(resp.text)
                pasted = true
            }

            if !pasted {
                // Focus moved or could not be positively verified; keep transcript in History
                // so the user can paste intentionally via ⇧⌘V or Copy without clobbering focus.
                if showOverlayHUD {
                    hud.update(.notice("Saved to History · focus changed"))
                } else if playSounds {
                    sounds.playError()
                }
            } else if showOverlayHUD {
                hud.update(.done(totalMs: totalMs))
            }

            let serverMs = safeMs(resp.timings_ms.server_total_ms)
            let inferMs = safeMs(resp.timings_ms.infer_ms)
            let entry = TranscriptEntry(
                timestamp: Date(),
                text: resp.text,
                backend: usedBackend,
                totalMs: totalMs,
                inferMs: inferMs,
                networkMs: max(0, totalMs - serverMs),
                audioDurationMs: Int(clamping: resp.audio_duration_ms),
                rawText: resp.raw_text,
                cleanupMode: cleanup.rawValue
            )
            // Both write on a background queue. The WAV comes from the in-memory samples, so a
            // retried clip's audio lands in recordings/ even though its .pcm is removed once the
            // transcript is safely on disk.
            historyStore.addTranscript(entry, onSaved: failedItem.map { item in
                { [weak self] saved in
                    if saved { self?.historyStore.removeFailed(item) }
                }
            })
            if keepAudio {
                historyStore.saveAudio(pcm16, for: entry.id)
            }
        } catch {
            lastError = error.localizedDescription
            let saved: Bool
            if let failedItem {
                historyStore.updateFailedError(failedItem, errorMessage: error.localizedDescription)
                saved = true
            } else {
                saved = historyStore.saveFailedAudio(pcm16, errorMessage: error.localizedDescription) != nil
            }
            if playSounds { sounds.playError() }
            if saved {
                showHUDError("Saved clip · \(error.localizedDescription)")
            } else {
                showHUDError("Save failed · \(error.localizedDescription)")
            }
        }
    }

    private func dispatchTranscription(pcm16: Data) async throws -> (TranscribeResponse, String, CleanupMode) {
        let cleanup = cleanupMode
        switch backendMode {
        case .network:
            let epGen = endpointGeneration
            guard let base = client.normalizeBaseURL(serverURL) else {
                throw TranscriptionError.invalidEndpoint("Invalid server URL")
            }
            do {
                let resp = try await client.postPCM16(pcm16, baseURL: base, timeout: 6.0, cleanup: cleanup)
                if endpointGeneration == epGen {
                    switch endpointStatus {
                    case .error, .unknown:
                        Task { [weak self] in await self?.testEndpointAndSync() }
                    case .connected, .checking:
                        break
                    }
                }
                return (resp, LatencyFormat.shortHost(base.host ?? "network"), cleanup)
            } catch {
                if endpointGeneration == epGen {
                    endpointStatus = .error(error.localizedDescription)
                }
                if autoFallbackToLocal && localModels.isInstalled && !localModels.isRemoving {
                    if showOverlayHUD { hud.update(.transcribing("local fallback")) }
                    let localURL = try await localModels.ensureHelperRunning()
                    let resp = try await client.postPCM16(pcm16, baseURL: localURL, timeout: 15.0, cleanup: cleanup)
                    return (resp, "local fallback", cleanup)
                }
                throw error
            }

        case .local:
            guard localModels.isInstalled && !localModels.isRemoving else {
                throw TranscriptionError.localUnavailable(
                    localModels.isRemoving ? "Local model is being removed" : "Local model not installed"
                )
            }
            let localURL = try await localModels.ensureHelperRunning()
            let resp = try await client.postPCM16(pcm16, baseURL: localURL, timeout: 15.0, cleanup: cleanup)
            return (resp, "local", cleanup)
        }
    }

    private func showHUDError(_ msg: String) {
        if showOverlayHUD {
            hud.update(.error(msg))
        }
    }

    // MARK: - UI helpers

    func requestMode(_ mode: BackendMode) {
        if mode == .local && !localModels.isInstalled {
            showLocalDownloadPrompt = true
            if localModels.isDownloading {
                switchToLocalWhenInstalled = true
            }
            return
        }
        showLocalDownloadPrompt = false
        if mode == .network {
            switchToLocalWhenInstalled = false
        }
        backendMode = mode
    }

    func downloadLocalModel(switchWhenReady: Bool) {
        switchToLocalWhenInstalled = switchWhenReady
        localModels.downloadModel()
    }

    func dismissLocalDownloadPrompt() {
        showLocalDownloadPrompt = false
        switchToLocalWhenInstalled = false
    }

    func removeLocalModel() {
        localModels.removeModel()
    }

    func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @discardableResult
    func pasteLastTranscript() -> Bool {
        guard capturePhase == .idle, let latest = history.first else { return false }
        let text = latest.text
        // Dispatch pasteboard IPC off the CGEventTap callback so promised pasteboard data cannot time out the tap.
        DispatchQueue.main.async { [weak self] in
            PasteController.paste(text)
            if self?.playSounds == true {
                self?.sounds.playStop()
            }
        }
        return true
    }

    var pinnedMicDisconnected: Bool {
        !inputDeviceUID.isEmpty && !inputDevices.contains(where: { $0.uid == inputDeviceUID })
    }

    var selectedMicLabel: String {
        if inputDeviceUID.isEmpty { return "System Default" }
        return inputDevices.first(where: { $0.uid == inputDeviceUID })?.name ?? "Disconnected mic"
    }

    /// Single source of truth for status dot color across both the popover and Settings sidebar.
    var statusTone: StatusTone {
        if isRecording { return .bad }
        if isTranscribing { return .caution }
        switch backendMode {
        case .local:
            return localModels.isInstalled ? .good : .bad
        case .network:
            switch endpointStatus {
            case .connected: return .good
            case .checking, .unknown: return .caution
            case .error:
                return (autoFallbackToLocal && localModels.isInstalled) ? .caution : .bad
            }
        }
    }

    var menuBarVisualState: MenuBarVisualState {
        if isRecording { return .recording }
        if isTranscribing { return .transcribing }
        if !accessibilityGranted || !microphoneGranted { return .warning }
        if backendMode == .local && !localModels.isInstalled {
            return .warning
        }
        if backendMode == .network, case .error = endpointStatus, !(autoFallbackToLocal && localModels.isInstalled) {
            return .warning
        }
        return .idle
    }

    var menuBarAccessibilityLabel: String {
        switch menuBarVisualState {
        case .idle: return "Ponder"
        case .recording: return "Ponder, listening"
        case .transcribing: return "Ponder, transcribing"
        case .warning: return "Ponder, attention needed"
        }
    }

    var shortServerHost: String {
        if let h = endpointStatus.health?.host {
            return LatencyFormat.shortHost(h)
        }
        if let host = client.normalizeBaseURL(serverURL)?.host {
            return LatencyFormat.shortHost(host)
        }
        return "server"
    }

    var statusSummaryLine: String {
        if isRecording { return "Listening…" }
        if isTranscribing { return "Transcribing…" }
        switch backendMode {
        case .network:
            switch endpointStatus {
            case .connected:
                return "Connected to \(shortServerHost)"
            case .checking:
                return "Checking \(shortServerHost)…"
            case .error:
                if autoFallbackToLocal && localModels.isInstalled {
                    return "Server offline · Local fallback ready"
                }
                return "Server unreachable"
            case .unknown:
                return "Network mode"
            }
        case .local:
            return localModels.isInstalled ? "Local Core ML ready" : "Local model not installed"
        }
    }
}
