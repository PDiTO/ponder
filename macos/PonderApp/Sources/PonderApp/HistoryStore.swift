import Foundation

enum FailedAudioLoadResult {
    case loaded(Data)
    case missing
    case readError(String)
}

@MainActor
final class HistoryStore: ObservableObject {
    static let retentionDays = 7
    private static let retentionInterval: TimeInterval = Double(retentionDays) * 86_400
    /// Enough for a week of all-day dictation, so the 7-day promise holds for heavy users.
    static let maxEntries = 2_000
    private static let maxFailedClips = 10
    /// Total size of saved dictation audio. Past this, the oldest audio is deleted first and those
    /// entries keep their text. 16 kHz mono 16-bit WAV is about 1.9 MB per minute.
    static let audioBudgetBytes = 1_000_000_000

    @Published var entries: [TranscriptEntry] = []
    @Published var failedRecordings: [FailedRecording] = []

    private let baseDir: URL
    private let historyURL: URL
    private let failedMetaURL: URL
    private let failedAudioDir: URL
    /// WAV audio of successful dictations, one file per History entry, named by entry id.
    let recordingsDir: URL
    /// True only when `failed.json` was cleanly loaded (or confirmed absent) at startup.
    /// Never flipped to true by later writes, so a corrupt index at launch cannot cause
    /// subsequent saves to sweep and delete older `.pcm` clips during the session.
    private var allowOrphanSweep = false
    /// The same guard for `recordings/`: true only when `history.json` was cleanly loaded
    /// (or confirmed absent) at startup, so a corrupt history never sweeps saved audio.
    private var allowAudioOrphanSweep = false
    /// Audio files still being written. The orphan sweep skips them until they are attached.
    private var pendingAudioNames: Set<String> = []
    /// Bumped by Clear History and Delete Audio, so audio still being written from before is
    /// deleted instead of attached when its write finishes.
    private var audioGeneration: UInt64 = 0
    /// Writes of `history.json` and every file operation in `recordings/` run here, in order, off
    /// the main thread. With up to 2,000 entries a history write takes ~10 ms, and the hotkey's
    /// event tap shares the main run loop, so none of it may block main. Because the queue is
    /// serial, an audio file is only deleted after the history write that dropped it, and a
    /// directory listing always reflects the writes and deletes queued before it.
    private let diskQueue = DispatchQueue(label: "ponder.history.disk", qos: .utility)

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        baseDir = appSupport.appendingPathComponent("Ponder", isDirectory: true)
        historyURL = baseDir.appendingPathComponent("history.json", isDirectory: false)
        failedMetaURL = baseDir.appendingPathComponent("failed.json", isDirectory: false)
        failedAudioDir = baseDir.appendingPathComponent("failed-recordings", isDirectory: true)
        recordingsDir = baseDir.appendingPathComponent("recordings", isDirectory: true)
        loadAndPrune()
    }

    func loadAndPrune() {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        if !FileManager.default.fileExists(atPath: historyURL.path) {
            entries = []
            allowAudioOrphanSweep = true
        } else if let data = try? Data(contentsOf: historyURL),
                  let decoded = try? decoder.decode([TranscriptEntry].self, from: data)
        {
            entries = decoded
            allowAudioOrphanSweep = true
        } else {
            // Keep the unreadable history as a backup (the next save replaces history.json) and
            // never sweep `recordings/` this session: the lost index may still name those files.
            allowAudioOrphanSweep = false
            let stamp = Int(Date().timeIntervalSince1970)
            let backupURL = baseDir.appendingPathComponent("history.corrupt-\(stamp).json", isDirectory: false)
            if !FileManager.default.fileExists(atPath: backupURL.path) {
                try? FileManager.default.copyItem(at: historyURL, to: backupURL)
            }
        }

        if !FileManager.default.fileExists(atPath: failedMetaURL.path) {
            failedRecordings = []
            allowOrphanSweep = true
        } else if let data = try? Data(contentsOf: failedMetaURL),
                  let decoded = try? decoder.decode([FailedRecording].self, from: data)
        {
            failedRecordings = decoded
            allowOrphanSweep = true
        } else {
            // Preserve the unreadable index as a backup and disable orphan sweeping for this session.
            allowOrphanSweep = false
            let stamp = Int(Date().timeIntervalSince1970)
            let backupURL = baseDir.appendingPathComponent("failed.corrupt-\(stamp).json", isDirectory: false)
            if !FileManager.default.fileExists(atPath: backupURL.path) {
                try? FileManager.default.copyItem(at: failedMetaURL, to: backupURL)
            }
        }

        pruneExpired()
        reconcileAudioFiles()
    }

    func pruneExpired() {
        pruneEntries(forceSave: false)
        pruneFailed()
    }

    private func pruneFailed() {
        let cutoff = Date().addingTimeInterval(-Self.retentionInterval)
        let oldFailed = failedRecordings
        var kept: [FailedRecording] = []
        var filesToDelete: [URL] = []
        for item in failedRecordings {
            let fileURL = failedAudioDir.appendingPathComponent(item.fileName)
            if item.timestamp >= cutoff && FileManager.default.fileExists(atPath: fileURL.path) {
                kept.append(item)
            } else {
                filesToDelete.append(fileURL)
            }
        }
        if kept.count > Self.maxFailedClips {
            for overflow in kept[Self.maxFailedClips...] {
                filesToDelete.append(failedAudioDir.appendingPathComponent(overflow.fileName))
            }
            kept = Array(kept.prefix(Self.maxFailedClips))
        }

        // Commit the pruned metadata index BEFORE deleting old audio clips so a failed
        // metadata write never leaves the retained index pointing at deleted files.
        if kept != oldFailed {
            failedRecordings = kept
            guard saveFailedMeta() else {
                failedRecordings = oldFailed
                return
            }
        }

        for url in filesToDelete {
            try? FileManager.default.removeItem(at: url)
        }

        // Only sweep unreferenced `.pcm` files when the startup index was cleanly loaded.
        guard allowOrphanSweep else { return }
        let validNames = Set(failedRecordings.map(\.fileName))
        if let files = try? FileManager.default.contentsOfDirectory(atPath: failedAudioDir.path) {
            for name in files where !validNames.contains(name) {
                try? FileManager.default.removeItem(at: failedAudioDir.appendingPathComponent(name))
            }
        }
    }

    /// Applies the 7-day, entry-cap and audio-budget rules to `entries` and saves if anything
    /// changed (or always, with `forceSave`). Audio files the rules release are deleted only after
    /// the new history is on disk.
    private func pruneEntries(forceSave: Bool, before: [TranscriptEntry]? = nil) {
        let previous = before ?? entries
        let pruned = HistoryRetention.prune(
            entries,
            cutoff: Date().addingTimeInterval(-Self.retentionInterval),
            maxEntries: Self.maxEntries,
            audioBudgetBytes: Self.audioBudgetBytes
        )
        let changed = pruned != entries
        if changed {
            entries = pruned
        }
        guard changed || forceSave else { return }
        persistHistory(deletingAudioOnSuccess: HistoryRetention.releasedAudio(old: previous, new: pruned))
    }

    /// Adds the entry to History immediately and writes `history.json` in the background, so it
    /// costs the main thread almost nothing. `onSaved` runs on the main thread once the write
    /// finished, with whether it succeeded.
    func addTranscript(_ entry: TranscriptEntry, onSaved: (@MainActor (Bool) -> Void)? = nil) {
        let previous = entries
        entries.insert(entry, at: 0)
        pruneEntries(forceSave: true, before: previous)
        pruneFailed()
        if let onSaved {
            afterPendingWrites(onSaved)
        }
    }

    func saveFailedAudio(_ pcm16: Data, errorMessage: String) -> FailedRecording? {
        guard !pcm16.isEmpty else { return nil }
        do {
            try FileManager.default.createDirectory(at: failedAudioDir, withIntermediateDirectories: true)
        } catch {
            return nil
        }

        let id = UUID()
        let fileName = "\(id.uuidString).pcm"
        let fileURL = failedAudioDir.appendingPathComponent(fileName)
        do {
            try pcm16.write(to: fileURL, options: .atomic)
        } catch {
            return nil
        }

        // 16 kHz mono 16-bit PCM = 32,000 bytes/sec = 32 bytes/ms.
        let durationMs = max(1, Int((Double(pcm16.count) / 32.0).rounded()))
        let item = FailedRecording(
            id: id,
            timestamp: Date(),
            audioDurationMs: durationMs,
            fileName: fileName,
            errorMessage: errorMessage
        )
        let previous = failedRecordings
        failedRecordings.insert(item, at: 0)
        // Commit metadata before pruning so a write failure rolls back without deleting older clips.
        guard saveFailedMeta() else {
            failedRecordings = previous
            try? FileManager.default.removeItem(at: fileURL)
            return nil
        }
        pruneExpired()
        return item
    }

    func loadFailedAudio(_ item: FailedRecording) -> FailedAudioLoadResult {
        let fileURL = failedAudioDir.appendingPathComponent(item.fileName)
        do {
            let data = try Data(contentsOf: fileURL)
            return .loaded(data)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            return .missing
        } catch {
            return .readError(error.localizedDescription)
        }
    }

    func removeFailed(_ item: FailedRecording) {
        let previous = failedRecordings
        failedRecordings.removeAll { $0.id == item.id }
        if saveFailedMeta() {
            try? FileManager.default.removeItem(at: failedAudioDir.appendingPathComponent(item.fileName))
        } else {
            failedRecordings = previous
        }
    }

    func updateFailedError(_ item: FailedRecording, errorMessage: String) {
        guard let idx = failedRecordings.firstIndex(where: { $0.id == item.id }) else { return }
        let old = failedRecordings[idx]
        failedRecordings[idx] = FailedRecording(
            id: old.id,
            timestamp: old.timestamp,
            audioDurationMs: old.audioDurationMs,
            fileName: old.fileName,
            errorMessage: errorMessage
        )
        saveFailedMeta()
    }

    /// Deletes every transcript and every saved dictation recording. Unsent recordings stay.
    func clearHistory() {
        entries.removeAll()
        audioGeneration &+= 1
        persistHistory(deletingAllAudioOnSuccess: true)
    }

    func clearFailedRecordings() {
        let old = failedRecordings
        failedRecordings.removeAll()
        guard saveFailedMeta() else {
            failedRecordings = old
            return
        }
        for item in old {
            try? FileManager.default.removeItem(at: failedAudioDir.appendingPathComponent(item.fileName))
        }
    }

    // MARK: - Dictation audio

    /// Total size of the audio History currently keeps.
    var totalAudioBytes: Int { HistoryRetention.totalAudioBytes(entries) }

    func audioURL(for entry: TranscriptEntry) -> URL? {
        guard let name = entry.audioFileName else { return nil }
        return recordingsDir.appendingPathComponent(name, isDirectory: false)
    }

    /// Writes `pcm16` as a WAV for an entry already in History, off the main thread, and attaches
    /// it to the entry once the file is safely on disk. On any failure the entry keeps its text
    /// and simply has no audio.
    func saveAudio(_ pcm16: Data, for entryID: UUID) {
        guard pcm16.count >= 2, entries.contains(where: { $0.id == entryID }) else { return }
        let fileName = HistoryRetention.audioFileName(for: entryID)
        let dir = recordingsDir
        let fileURL = dir.appendingPathComponent(fileName, isDirectory: false)
        let generation = audioGeneration
        pendingAudioNames.insert(fileName)

        diskQueue.async { [weak self] in
            let wav = WAVFile.data(fromPCM16: pcm16)
            var written = false
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try wav.write(to: fileURL, options: .atomic)
                written = true
            } catch {
                try? FileManager.default.removeItem(at: fileURL)
            }
            let byteCount = wav.count
            // Main-queue FIFO matters: `reconcileAudioFiles` hops back the same way, so its result
            // is applied in the same order its listing ran relative to this write.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    // If the store is gone the file is an orphan, swept on the next launch.
                    guard let self else { return }
                    self.pendingAudioNames.remove(fileName)
                    guard written else { return }
                    self.attachAudio(fileName, bytes: byteCount, to: entryID, generation: generation)
                }
            }
        }
    }

    private func attachAudio(_ fileName: String, bytes: Int, to entryID: UUID, generation: UInt64) {
        guard generation == audioGeneration,
              let idx = entries.firstIndex(where: { $0.id == entryID })
        else {
            // History was cleared, audio was deleted, or the entry expired while writing.
            deleteAudioFiles([fileName])
            return
        }
        entries[idx].audioFileName = fileName
        entries[idx].audioBytes = bytes
        // Saves the reference and enforces the audio budget now that this file counts against it.
        pruneEntries(forceSave: true)
    }

    /// Deletes every saved dictation recording. Transcripts stay in History.
    func deleteAllAudio() {
        if entries.contains(where: \.hasAudio) {
            entries = entries.map { $0.withoutAudio() }
        }
        audioGeneration &+= 1
        persistHistory(deletingAllAudioOnSuccess: true)
    }

    /// Lists `recordings/` off the main thread, then drops references to files that are gone and,
    /// when the startup history loaded cleanly, deletes `.wav` files no entry references.
    func reconcileAudioFiles() {
        let dir = recordingsDir
        diskQueue.async { [weak self] in
            let fm = FileManager.default
            let onDisk: Set<String>
            if !fm.fileExists(atPath: dir.path) {
                onDisk = []
            } else if let names = try? fm.contentsOfDirectory(atPath: dir.path) {
                onDisk = Set(names)
            } else {
                // Unreadable right now: change nothing rather than guess.
                return
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.applyAudioListing(onDisk)
                }
            }
        }
    }

    private func applyAudioListing(_ onDisk: Set<String>) {
        if entries.contains(where: { $0.audioFileName.map { !onDisk.contains($0) } ?? false }) {
            entries = entries.map { entry in
                guard let name = entry.audioFileName, !onDisk.contains(name) else { return entry }
                return entry.withoutAudio()
            }
            persistHistory()
        }

        guard allowAudioOrphanSweep else { return }
        let referenced = Set(entries.compactMap(\.audioFileName)).union(pendingAudioNames)
        let orphans = onDisk.filter { HistoryRetention.isAudioFileName($0) && !referenced.contains($0) }
        deleteAudioFiles(Array(orphans))
    }

    private func deleteAudioFiles(_ names: [String]) {
        guard !names.isEmpty else { return }
        let dir = recordingsDir
        diskQueue.async {
            Self.removeAudio(names, in: dir)
        }
    }

    /// Blocks until queued history and audio writes have finished. Only for app termination.
    func flushPendingWrites() {
        diskQueue.sync {}
    }

    /// Runs `body` on the main thread after every disk write queued so far, with whether the
    /// most recent `history.json` write succeeded.
    private func afterPendingWrites(_ body: @escaping @MainActor (Bool) -> Void) {
        diskQueue.async { [weak self] in
            // Read here, in queue order, so a later write cannot change the answer.
            let ok = self?.lastHistoryWriteSucceeded ?? false
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    body(ok)
                }
            }
        }
    }

    // MARK: - Writing

    /// Set on `diskQueue` by each history write, read on main after hopping back from that queue.
    nonisolated(unsafe) private var lastHistoryWriteSucceeded = true

    /// Writes a snapshot of `entries` on `diskQueue`. Audio deletions that depend on the new
    /// history run on the same queue only if the write succeeded, so `history.json` never names a
    /// deleted file. If the write fails, the in-memory History stays as it is and the next save
    /// writes it; files that were not deleted become orphans for the next sweep.
    private func persistHistory(
        deletingAudioOnSuccess released: [String] = [],
        deletingAllAudioOnSuccess: Bool = false
    ) {
        let snapshot = entries
        let historyURL = historyURL
        let baseDir = baseDir
        let recordingsDir = recordingsDir
        diskQueue.async { [weak self] in
            let ok = Self.writeHistory(snapshot, to: historyURL, baseDir: baseDir)
            self?.lastHistoryWriteSucceeded = ok
            guard ok else { return }
            Self.removeAudio(released, in: recordingsDir)
            if deletingAllAudioOnSuccess {
                // Only for explicit user requests (Clear History, Delete Audio): every `.wav`,
                // including ones a corrupt or older history no longer names. Writes still in
                // flight belong to an earlier `audioGeneration` and delete themselves when done.
                let fm = FileManager.default
                if let names = try? fm.contentsOfDirectory(atPath: recordingsDir.path) {
                    Self.removeAudio(names.filter(HistoryRetention.isAudioFileName), in: recordingsDir)
                }
            }
        }
    }

    nonisolated private static func writeHistory(_ entries: [TranscriptEntry], to url: URL, baseDir: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(entries)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    nonisolated private static func removeAudio(_ names: [String], in dir: URL) {
        for name in names {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name, isDirectory: false))
        }
    }

    @discardableResult
    private func saveFailedMeta() -> Bool {
        do {
            try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(failedRecordings)
            try data.write(to: failedMetaURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}
