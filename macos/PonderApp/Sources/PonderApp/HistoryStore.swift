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
    private static let maxEntries = 200
    private static let maxFailedClips = 10

    @Published var entries: [TranscriptEntry] = []
    @Published var failedRecordings: [FailedRecording] = []

    private let baseDir: URL
    private let historyURL: URL
    private let failedMetaURL: URL
    private let failedAudioDir: URL
    /// True only when `failed.json` was cleanly loaded (or confirmed absent) at startup.
    /// Never flipped to true by later writes, so a corrupt index at launch cannot cause
    /// subsequent saves to sweep and delete older `.pcm` clips during the session.
    private var allowOrphanSweep = false

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        baseDir = appSupport.appendingPathComponent("Ponder", isDirectory: true)
        historyURL = baseDir.appendingPathComponent("history.json", isDirectory: false)
        failedMetaURL = baseDir.appendingPathComponent("failed.json", isDirectory: false)
        failedAudioDir = baseDir.appendingPathComponent("failed-recordings", isDirectory: true)
        loadAndPrune()
    }

    func loadAndPrune() {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        if let data = try? Data(contentsOf: historyURL),
           let decoded = try? decoder.decode([TranscriptEntry].self, from: data)
        {
            entries = decoded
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
    }

    func pruneExpired() {
        let cutoff = Date().addingTimeInterval(-Self.retentionInterval)
        let oldEntryCount = entries.count
        entries.removeAll { $0.timestamp < cutoff }
        if entries.count > Self.maxEntries {
            entries.removeLast(entries.count - Self.maxEntries)
        }
        if entries.count != oldEntryCount {
            saveHistory()
        }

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

    @discardableResult
    func addTranscript(_ entry: TranscriptEntry) -> Bool {
        let previous = entries
        entries.insert(entry, at: 0)
        guard saveHistory() else {
            entries = previous
            return false
        }
        pruneExpired()
        return true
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

    func clearHistory() {
        entries.removeAll()
        saveHistory()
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

    @discardableResult
    private func saveHistory() -> Bool {
        do {
            try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(entries)
            try data.write(to: historyURL, options: .atomic)
            return true
        } catch {
            return false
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
