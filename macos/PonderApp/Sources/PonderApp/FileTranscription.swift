import Accelerate
import AVFoundation
import Foundation

// Transcribing an audio or video file: decode it to 16 kHz mono PCM16 a little at a time, cut it
// into pieces of about two minutes at pauses, send the pieces one after another through an
// injected function and join their text. Nothing in this file touches the UI, History or the
// network, so all of it runs under `swift test`.

enum FileTranscription {
    static let sampleRate = 16_000
    /// Longest piece sent in one request. Short pieces keep dictation responsive: a dictation made
    /// while a file runs waits for at most one piece, about 0.3 s on the server and 0.6 s locally.
    static let maxPieceSamples = 120 * sampleRate
    /// Waits before each retry of a piece that failed. Three retries, then the job stops.
    static let retryDelays: [Duration] = [.seconds(1), .seconds(3), .seconds(8)]
    /// Longest wait for the first byte of a reply, or between bytes. Long enough for a server that
    /// is reloading its model or finishing another request.
    static let pieceIdleTimeout: TimeInterval = 20

    /// Time allowed for one piece from start to finish. It grows with the piece's length and sits
    /// far above the measured times (a 2 minute piece takes well under a second), so it only ends
    /// requests that are stuck. Dictation keeps its own much shorter limits.
    static func pieceTimeout(seconds: Double) -> TimeInterval {
        30 + max(0, seconds) / 2
    }

    /// "4:10", or "1:02:10" from an hour on.
    static func clock(_ ms: Int) -> String {
        let total = max(0, ms) / 1000
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    /// "4:10 of 12:04", or just "4:10" when the length is not known.
    static func position(_ ms: Int, of durationMs: Int?) -> String {
        guard let durationMs, durationMs > 0 else { return clock(ms) }
        return "\(clock(min(ms, durationMs))) of \(clock(durationMs))"
    }

    static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: \.isWhitespace).count
    }

    /// "1,204 words" or "1 word".
    static func words(_ text: String) -> String {
        let n = wordCount(text)
        return n == 1 ? "1 word" : "\(n.formatted()) words"
    }

    /// The pieces' text with a blank line between pieces, so a long transcript has paragraph breaks
    /// at pauses. Pieces with no words (silence) are left out.
    static func join(_ texts: [String]) -> String {
        texts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    /// Runs `operation`, or throws `FileTranscriptionError.timedOut` once `seconds` have passed.
    static func withTimeout<T: Sendable>(
        _ seconds: TimeInterval,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                throw FileTranscriptionError.timedOut(seconds)
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw CancellationError() }
            return first
        }
    }
}

enum FileTranscriptionError: LocalizedError, Equatable {
    case missing(String)
    case folder(String)
    case cannotOpen(String, String)
    case unsupported(String)
    case noAudio(String)
    case decodeFailed(String, String)
    case timedOut(TimeInterval)

    var errorDescription: String? {
        switch self {
        case .missing(let name):
            return "\(name) is no longer there."
        case .folder(let name):
            return "\(name) is a folder. Drop the audio or video file itself."
        case .cannotOpen(let name, let reason):
            return "Can't open \(name): \(reason)"
        case .unsupported(let name):
            return "Can't read audio from \(name). Ponder reads m4a, mp3, wav, aiff, caf, flac, mp4, mov and m4v."
        case .noAudio(let name):
            return "\(name) has no audio."
        case .decodeFailed(let name, let reason):
            return "Couldn't finish reading \(name): \(reason)"
        case .timedOut(let seconds):
            return "No reply after \(Int(seconds)) s."
        }
    }
}

// MARK: - Decoding

/// Audio as 16 kHz mono PCM16, a chunk at a time.
protocol PCMChunkSource: AnyObject {
    /// The length the file declares, if any. The decoded length is what counts.
    var durationMs: Int? { get }
    /// The next few thousand samples, or nil at the end.
    func nextChunk() throws -> [Int16]?
    /// Stops decoding early.
    func cancel()
}

/// Reads any audio AVFoundation decodes, including the audio of mp4, mov and m4v videos, as
/// 16 kHz mono PCM16 a chunk at a time, so an hour-long file never sits in memory. Every audio
/// track is mixed in, so a recording with the microphone and the other side on separate tracks
/// keeps both, and stereo is mixed down rather than one channel dropped.
final class AudioFileDecoder: PCMChunkSource {
    let fileName: String
    let durationMs: Int?
    private let reader: AVAssetReader
    private let output: AVAssetReaderAudioMixOutput
    /// Float samples to PCM16. AVFoundation mixes channels down keeping their power, so a stereo
    /// file whose channels match comes out 1.41 times as loud as either channel and would clip.
    private let scale: Float

    private init(fileName: String, durationMs: Int?, reader: AVAssetReader, output: AVAssetReaderAudioMixOutput, channels: Int) {
        self.fileName = fileName
        self.durationMs = durationMs
        self.reader = reader
        self.output = output
        scale = 32_768 * (channels >= 2 ? Float(0.5).squareRoot() : 1)
    }

    static var outputSettings: [String: Any] {
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = kAudioChannelLayoutTag_Mono
        return [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Double(FileTranscription.sampleRate),
            AVNumberOfChannelsKey: 1,
            AVChannelLayoutKey: Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size),
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
    }

    static func open(_ url: URL) async throws -> AudioFileDecoder {
        let name = url.lastPathComponent
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw FileTranscriptionError.missing(name)
        }
        guard !isDirectory.boolValue else { throw FileTranscriptionError.folder(name) }
        // Surfaces a missing permission as itself instead of as an unsupported format.
        do {
            try FileHandle(forReadingFrom: url).close()
        } catch {
            throw FileTranscriptionError.cannotOpen(name, Self.reason(error))
        }

        let asset = AVURLAsset(url: url)
        let audioTracks: [AVAssetTrack]
        let allTracks: [AVAssetTrack]
        do {
            allTracks = try await asset.load(.tracks)
            audioTracks = try await asset.loadTracks(withMediaType: .audio)
        } catch {
            throw FileTranscriptionError.unsupported(name)
        }
        guard !audioTracks.isEmpty else {
            throw allTracks.isEmpty ? FileTranscriptionError.unsupported(name) : FileTranscriptionError.noAudio(name)
        }
        var enabled: [AVAssetTrack] = []
        for track in audioTracks {
            let isEnabled = (try? await track.load(.isEnabled)) ?? true
            if isEnabled { enabled.append(track) }
        }
        let tracks = enabled.isEmpty ? audioTracks : enabled
        var channels = 1
        for track in tracks {
            for format in (try? await track.load(.formatDescriptions)) ?? [] {
                if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee {
                    channels = max(channels, Int(asbd.mChannelsPerFrame))
                }
            }
        }

        var durationMs: Int?
        if let duration = try? await asset.load(.duration), duration.isNumeric {
            let seconds = duration.seconds
            if seconds.isFinite, seconds > 0 { durationMs = Int((seconds * 1000).rounded()) }
        }

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw FileTranscriptionError.unsupported(name)
        }
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw FileTranscriptionError.unsupported(name) }
        reader.add(output)
        guard reader.startReading() else { throw FileTranscriptionError.unsupported(name) }
        return AudioFileDecoder(fileName: name, durationMs: durationMs, reader: reader, output: output, channels: channels)
    }

    func nextChunk() throws -> [Int16]? {
        // Each buffer is released here, not when some outer pool drains, so memory stays flat.
        try autoreleasepool {
            guard let buffer = output.copyNextSampleBuffer() else {
                switch reader.status {
                case .failed:
                    throw FileTranscriptionError.decodeFailed(fileName, reader.error.map(Self.reason) ?? "unknown error")
                case .cancelled:
                    throw CancellationError()
                default:
                    return nil
                }
            }
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { return [] }
            let count = CMBlockBufferGetDataLength(block) / MemoryLayout<Float>.size
            guard count > 0 else { return [] }
            var status = kCMBlockBufferNoErr
            var floats = [Float](unsafeUninitializedCapacity: count) { out, initialized in
                status = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * MemoryLayout<Float>.size, destination: out.baseAddress!)
                initialized = status == kCMBlockBufferNoErr ? count : 0
            }
            guard status == kCMBlockBufferNoErr else {
                throw FileTranscriptionError.decodeFailed(fileName, "audio buffer error \(status)")
            }
            // 16-bit sources come back exactly: AVFoundation reads them as s / 32768.
            vDSP.multiply(scale, floats, result: &floats)
            vDSP.clip(floats, to: -32_768...32_767, result: &floats)
            var samples = [Int16](repeating: 0, count: count)
            vDSP.convertElements(of: floats, to: &samples, rounding: .towardNearestInteger)
            return samples
        }
    }

    func cancel() {
        if reader.status == .reading { reader.cancelReading() }
    }

    private static func reason(_ error: Error) -> String {
        let ns = error as NSError
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError, ns.domain == NSCocoaErrorDomain {
            return underlying.localizedDescription
        }
        return ns.localizedDescription
    }
}

// MARK: - Splitting

/// Cuts a stream of 16 kHz samples into consecutive pieces of at most `maxPiece` samples by the
/// rule of `split_at_pauses` in ponder-core: while more than `maxPiece` samples are left, the cut
/// goes in the middle of the quietest 200 ms in the back half of the span the next piece may
/// cover. It needs only that span to decide, so fed the same audio in any chunk sizes it makes the
/// same cuts as the Rust function does on the whole buffer, holding at most one piece plus one
/// chunk. The pieces cover every sample, in order, with no overlap.
struct PauseSplitter {
    /// Energy is measured in 20 ms frames.
    static let frame = 320
    /// The quietest stretch searched for is 10 frames, 200 ms.
    static let pauseFrames = 10

    struct Piece: Equatable {
        /// Offset of the first sample in the whole stream.
        let start: Int
        let samples: [Int16]
        var end: Int { start + samples.count }
    }

    let maxPiece: Int
    private var pending: [Int16] = []
    private var pendingStart = 0

    init(maxPiece: Int) {
        precondition(maxPiece > 0)
        self.maxPiece = maxPiece
    }

    /// Adds samples and returns the pieces that are now final.
    mutating func append(_ samples: [Int16]) -> [Piece] {
        pending.append(contentsOf: samples)
        var pieces: [Piece] = []
        while pending.count > maxPiece {
            let cut = Self.cutPoint(pending, maxPiece: maxPiece)
            pieces.append(Piece(start: pendingStart, samples: Array(pending[..<cut])))
            pending.removeFirst(cut)
            pendingStart += cut
        }
        return pieces
    }

    /// The last piece, at most `maxPiece` samples; nil if nothing is left.
    mutating func finish() -> Piece? {
        guard !pending.isEmpty else { return nil }
        let piece = Piece(start: pendingStart, samples: pending)
        pendingStart += pending.count
        pending = []
        return piece
    }

    /// Where the piece starting at `samples[0]` ends, for more than `maxPiece` samples.
    static func cutPoint(_ samples: [Int16], maxPiece: Int) -> Int {
        let maxFrames = maxPiece / frame
        // Too short to search for a pause: a plain fixed cut, as in Rust.
        guard maxFrames >= 2 * pauseFrames else { return maxPiece }
        let lo = maxFrames / 2
        let hi = maxFrames - pauseFrames
        // prefix[f] is the energy of frames 0..<f, so a stretch's energy is one subtraction.
        // Integer sums are exact, so ties are decided the same way every time.
        var prefix = [Int64](repeating: 0, count: maxFrames + 1)
        samples.withUnsafeBufferPointer { buf in
            for f in 0..<maxFrames {
                var energy: Int64 = 0
                for i in (f * frame)..<((f + 1) * frame) {
                    let s = Int64(buf[i])
                    energy += s * s
                }
                prefix[f + 1] = prefix[f] + energy
            }
        }
        var best = lo
        var bestEnergy = Int64.max
        for f in lo...hi {
            let energy = prefix[f + pauseFrames] - prefix[f]
            // Later wins a tie, so a long silence yields the longest piece.
            if energy <= bestEnergy {
                best = f
                bestEnergy = energy
            }
        }
        return (best + pauseFrames / 2) * frame
    }
}

// MARK: - Running a file

/// One piece on its way to a backend.
struct FilePiece: Sendable {
    let index: Int
    /// Offset of the first sample in the whole file, at 16 kHz.
    let startSample: Int
    /// Little-endian 16 kHz mono PCM16, as `/v1/transcribe` takes it.
    let pcm16: Data

    var sampleCount: Int { pcm16.count / 2 }
    var seconds: Double { Double(sampleCount) / Double(FileTranscription.sampleRate) }
}

/// What a backend made of one piece. Empty text for silence.
struct FilePieceText: Sendable, Equatable {
    var text: String
    var backend: String
    var inferMs: Int
}

struct FileTranscriptionProgress: Sendable, Equatable {
    /// How far the text reaches, from the start of the file.
    var positionMs: Int
    var durationMs: Int?
    /// The joined text so far.
    var text: String
}

struct FileTranscriptionResult {
    enum Ending {
        case finished
        case cancelled
        case failed(Error)
    }

    var ending: Ending
    var text: String = ""
    /// How far the text reaches, from the start of the file.
    var transcribedMs: Int = 0
    /// Length of the audio: everything decoded once finished, else the declared length if known.
    var durationMs: Int?
    var pieces: Int = 0
    var inferMs: Int = 0
    /// Backend of the last piece, e.g. "ai" or "local fallback".
    var backend: String?

    var isComplete: Bool {
        if case .finished = ending { return true }
        return false
    }
}

/// Decodes, splits, sends and joins. Cancel the task running it to stop; the result then keeps
/// the text of every piece that finished.
struct FileTranscriber {
    var maxPieceSamples = FileTranscription.maxPieceSamples
    var retryDelays = FileTranscription.retryDelays

    typealias Transcribe = @Sendable (FilePiece) async throws -> FilePieceText
    typealias Progress = @Sendable (FileTranscriptionProgress) async -> Void

    func transcribe(
        file url: URL,
        transcribe: Transcribe,
        progress: Progress = { _ in }
    ) async -> FileTranscriptionResult {
        let decoder: AudioFileDecoder
        do {
            decoder = try await AudioFileDecoder.open(url)
        } catch {
            return FileTranscriptionResult(ending: Task.isCancelled ? .cancelled : .failed(error))
        }
        return await run(decoder, name: url.lastPathComponent, transcribe: transcribe, progress: progress)
    }

    func run(
        _ source: PCMChunkSource,
        name: String,
        transcribe: Transcribe,
        progress: Progress = { _ in }
    ) async -> FileTranscriptionResult {
        let sr = FileTranscription.sampleRate
        let ms = { (samples: Int) in Int((Double(samples) * 1000 / Double(sr)).rounded()) }
        var splitter = PauseSplitter(maxPiece: maxPieceSamples)
        var texts: [String] = []
        var result = FileTranscriptionResult(ending: .finished, durationMs: source.durationMs)
        var decoded = 0
        var transcribedSamples = 0

        func send(_ piece: PauseSplitter.Piece) async throws {
            let data = piece.samples.withUnsafeBytes { Data($0) }
            let filePiece = FilePiece(index: result.pieces, startSample: piece.start, pcm16: data)
            var attempt = 0
            while true {
                try Task.checkCancellation()
                do {
                    let heard = try await transcribe(filePiece)
                    texts.append(heard.text)
                    result.pieces += 1
                    result.inferMs += max(0, heard.inferMs)
                    result.backend = heard.backend
                    transcribedSamples = piece.end
                    await progress(FileTranscriptionProgress(
                        positionMs: ms(transcribedSamples),
                        durationMs: source.durationMs,
                        text: FileTranscription.join(texts)
                    ))
                    return
                } catch {
                    // A cancelled request fails with its own error (URLError.cancelled); never retry it.
                    if Task.isCancelled || error is CancellationError { throw CancellationError() }
                    guard attempt < retryDelays.count else { throw error }
                    try await Task.sleep(for: retryDelays[attempt])
                    attempt += 1
                }
            }
        }

        do {
            await progress(FileTranscriptionProgress(positionMs: 0, durationMs: source.durationMs, text: ""))
            while true {
                try Task.checkCancellation()
                guard let chunk = try source.nextChunk() else { break }
                decoded += chunk.count
                for piece in splitter.append(chunk) {
                    try await send(piece)
                }
            }
            if let last = splitter.finish() {
                try await send(last)
            }
            guard decoded > 0 else { throw FileTranscriptionError.noAudio(name) }
            result.durationMs = ms(decoded)
        } catch {
            source.cancel()
            result.ending = (Task.isCancelled || error is CancellationError) ? .cancelled : .failed(error)
        }
        result.text = FileTranscription.join(texts)
        result.transcribedMs = ms(transcribedSamples)
        return result
    }
}

/// A file waiting for, going through, or stopped in transcription, as History shows it.
struct FileJob: Identifiable, Equatable {
    enum Status: Equatable {
        case queued
        case running
        /// Ended without a complete transcript. Stays listed until dismissed.
        case failed(String)
    }

    let id: UUID
    let url: URL
    var status: Status = .queued
    var positionMs = 0
    var durationMs: Int?

    init(id: UUID = UUID(), url: URL) {
        self.id = id
        self.url = url
    }

    var name: String { url.lastPathComponent }
    var isRunning: Bool { status == .running }

    var positionText: String { FileTranscription.position(positionMs, of: durationMs) }

    /// 0...1 once the length is known.
    var fraction: Double? {
        guard let durationMs, durationMs > 0 else { return nil }
        return min(1, max(0, Double(positionMs) / Double(durationMs)))
    }
}
