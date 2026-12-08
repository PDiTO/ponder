import Foundation

enum BackendMode: String, CaseIterable, Identifiable, Codable {
    case network
    case local

    var id: String { rawValue }

    var label: String {
        switch self {
        case .network: return "Network (Tailscale)"
        case .local: return "Local (Apple Silicon)"
        }
    }

    var shortLabel: String {
        switch self {
        case .network: return "Network"
        case .local: return "Local"
        }
    }

    var symbolName: String {
        switch self {
        case .network: return "network"
        case .local: return "cpu"
        }
    }
}

enum CleanupMode: String, CaseIterable, Identifiable, Codable {
    case off
    case fast

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .off: return "Off"
        case .fast: return "Fast"
        }
    }

    var symbolName: String {
        switch self {
        case .off: return "text.alignleft"
        case .fast: return "bolt"
        }
    }

    var detail: String {
        switch self {
        case .off:
            return "Raw transcript plus your Vocabulary words and replacements."
        case .fast:
            return "Deterministic rules (< 1 ms): numbers and versions (120, v0.2.0), codes (T3456), filler words, and spoken corrections (\"no wait\")."
        }
    }
}

enum HotkeyPreset: String, CaseIterable, Identifiable, Codable {
    case optionCommand
    case rightOption
    case rightCommand
    case fnKey
    case controlSpace

    var id: String { rawValue }

    var label: String {
        switch self {
        case .optionCommand: return "Option + Command (⌥⌘)"
        case .rightOption: return "Right Option (⌥)"
        case .rightCommand: return "Right Command (⌘)"
        case .fnKey: return "Fn / Globe"
        case .controlSpace: return "Control + Space"
        }
    }

    /// Compact glyphs for running text: "Hold or tap ⌥⌘ to dictate."
    var shortLabel: String {
        switch self {
        case .optionCommand: return "⌥⌘"
        case .rightOption: return "Right ⌥"
        case .rightCommand: return "Right ⌘"
        case .fnKey: return "Fn"
        case .controlSpace: return "⌃Space"
        }
    }

    /// One-line note shown under the hotkey picker.
    var hint: String {
        switch self {
        case .optionCommand: return "Either ⌥ with either ⌘. Shortcuts like ⌥⌘I still pass through."
        case .rightOption: return "Left ⌥ keeps typing accents as usual."
        case .rightCommand: return "Left ⌘ shortcuts are untouched."
        case .fnKey: return "Set the Globe key to “Do Nothing” in Keyboard settings."
        case .controlSpace: return "Turn off the macOS ⌃Space input-source shortcut first."
        }
    }
}

enum PasteLastHotkeyPreset: String, CaseIterable, Identifiable, Codable {
    case shiftCommandV
    case controlCommandV
    case optionShiftV
    case off

    var id: String { rawValue }

    var label: String {
        switch self {
        case .shiftCommandV: return "Shift + Command + V (⇧⌘V)"
        case .controlCommandV: return "Control + Command + V (⌃⌘V)"
        case .optionShiftV: return "Option + Shift + V (⌥⇧V)"
        case .off: return "Off"
        }
    }

    var shortLabel: String {
        switch self {
        case .shiftCommandV: return "⇧⌘V"
        case .controlCommandV: return "⌃⌘V"
        case .optionShiftV: return "⌥⇧V"
        case .off: return "Off"
        }
    }
}

struct HealthResponse: Codable, Equatable {
    let ok: Bool
    let service: String
    let version: String
    let host: String
    let engine: String
    let model: String
    let vocab_words: Int
    let vocab_aliases: Int
    let load_s: Double
    /// Whether the model was in memory at the last health check. Missing from older servers.
    let model_loaded: Bool?
    /// Minutes without dictation before the server frees GPU memory; 0 = never. Missing from older servers.
    let idle_minutes: Int?
}

struct TimingsMs: Codable, Equatable {
    let decode_ms: Double
    let infer_ms: Double
    let post_ms: Double
    let server_total_ms: Double
}

struct TranscribeResponse: Codable, Equatable {
    let text: String
    let raw_text: String
    let model: String
    let audio_duration_ms: UInt64
    let skipped_silence: Bool
    let timings_ms: TimingsMs
}

struct VocabConfig: Codable, Equatable {
    var words: [String]
    var aliases: [String: String]

    static let empty = VocabConfig(words: [], aliases: [:])
}

struct LocalModelStatus: Codable, Equatable {
    let installed: Bool
    let model: String
    let size_bytes: UInt64
    let models_dir: String
}

enum EndpointStatus: Equatable {
    case unknown
    case checking
    case connected(HealthResponse, pingMs: Int)
    case error(String)

    var isHealthy: Bool {
        if case .connected = self { return true }
        return false
    }

    /// Round-trip time of the last successful /health probe.
    var pingMs: Int? {
        if case .connected(_, let ping) = self { return ping }
        return nil
    }

    var health: HealthResponse? {
        if case .connected(let h, _) = self { return h }
        return nil
    }
}

struct TranscriptEntry: Identifiable, Codable, Equatable {
    let id: UUID
    let timestamp: Date
    let text: String
    let backend: String
    /// Key-up to text-ready, measured on the Mac.
    let totalMs: Int
    /// Model inference only (CUDA on the server, Core ML locally).
    let inferMs: Int
    /// Everything outside the server's own work: upload, Tailscale hops, response.
    let networkMs: Int
    let audioDurationMs: Int
    /// The server's transcript before cleanup (`raw_text`). Missing from older entries.
    let rawText: String?
    /// The cleanup mode requested for this take (`CleanupMode.rawValue`). Stored as a plain string
    /// so an unknown future mode never stops `history.json` from loading.
    let cleanupMode: String?
    /// WAV file name in `recordings/`, set only once the file is on disk. Nil when no audio was kept.
    var audioFileName: String?
    /// Size of that WAV file in bytes, used for the audio budget without touching the disk.
    var audioBytes: Int?
    /// Set when the text came from an audio or video file rather than dictation: the file's name.
    /// `totalMs` is then the whole job's time and `audioDurationMs` the file's length.
    let sourceFileName: String?
    /// For a file job that failed or was cancelled: how far into the file the text reaches, in ms.
    /// Nil when the whole file was transcribed.
    let incompleteAtMs: Int?

    init(
        id: UUID = UUID(),
        timestamp: Date,
        text: String,
        backend: String,
        totalMs: Int,
        inferMs: Int,
        networkMs: Int,
        audioDurationMs: Int,
        rawText: String? = nil,
        cleanupMode: String? = nil,
        audioFileName: String? = nil,
        audioBytes: Int? = nil,
        sourceFileName: String? = nil,
        incompleteAtMs: Int? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.text = text
        self.backend = backend
        self.totalMs = totalMs
        self.inferMs = inferMs
        self.networkMs = networkMs
        self.audioDurationMs = audioDurationMs
        self.rawText = rawText
        self.cleanupMode = cleanupMode
        self.audioFileName = audioFileName
        self.audioBytes = audioBytes
        self.sourceFileName = sourceFileName
        self.incompleteAtMs = incompleteAtMs
    }

    var hasAudio: Bool { audioFileName != nil }

    /// Transcribed from a file. Latency figures and charts leave these out.
    var isFile: Bool { sourceFileName != nil }
    var isIncomplete: Bool { incompleteAtMs != nil }

    /// For a transcribed file, where a dictation shows its timing: the file's length, or how far an
    /// incomplete one got ("Incomplete · 4:10 of 12:04").
    var fileDetail: String {
        if let at = incompleteAtMs {
            return "Incomplete · \(FileTranscription.position(at, of: audioDurationMs))"
        }
        return FileTranscription.clock(audioDurationMs)
    }

    /// What a History row shows. For a file, the start of the text with paragraph breaks removed:
    /// a few hundred characters fill the row's three lines, so an hour-long transcript costs a row
    /// no more than a dictation does.
    var preview: String {
        guard isFile else { return text }
        return String(text.prefix(600)).replacingOccurrences(of: "\n\n", with: " ")
    }

    /// Bytes this entry's audio counts against the budget. Falls back to an estimate from the
    /// duration (16 kHz mono 16-bit = 32 bytes per ms, plus the WAV header) if the size is missing.
    var audioBudgetBytes: Int {
        guard hasAudio else { return 0 }
        if let audioBytes { return max(0, audioBytes) }
        return WAVFile.headerSize + max(0, audioDurationMs) * 32
    }

    /// The same entry with its audio reference removed; the transcript is untouched.
    func withoutAudio() -> TranscriptEntry {
        var copy = self
        copy.audioFileName = nil
        copy.audioBytes = nil
        return copy
    }

    var isLocal: Bool { backend.hasPrefix("local") }

    /// Short source for pills: "ai" rather than "ai.tailnet.ts.net", or "Local".
    var backendLabel: String {
        if isLocal { return backend.contains("fallback") ? "Local fallback" : "Local" }
        // Keep IP addresses whole; trim MagicDNS names to the machine name.
        if backend.allSatisfy({ $0.isNumber || $0 == "." || $0 == ":" }) { return backend }
        return backend.split(separator: ".").first.map(String.init) ?? backend
    }

    /// "GPU" for the CUDA server, "Core ML" for the on-device helper.
    var engineLabel: String { isLocal ? "Core ML" : "GPU" }

    /// Seconds of audio transcribed per second of inference, e.g. 455x.
    var realtimeFactor: Double? {
        guard inferMs > 0, audioDurationMs > 0 else { return nil }
        return Double(audioDurationMs) / Double(inferMs)
    }
}

/// Saved only when transcription fails, so a long spoken take is never lost.
/// Pruned automatically after 7 days or deleted immediately once retried.
struct FailedRecording: Identifiable, Codable, Equatable {
    let id: UUID
    let timestamp: Date
    let audioDurationMs: Int
    let fileName: String
    let errorMessage: String
}

struct AudioDeviceInfo: Identifiable, Hashable {
    let id: UInt32
    let uid: String
    let name: String
}
