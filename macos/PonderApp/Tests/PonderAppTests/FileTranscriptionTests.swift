import Accelerate
import AVFoundation
import Foundation
import XCTest
@testable import PonderApp

// Every file these tests read is generated into a fresh temporary folder and deleted afterwards.

// MARK: - Fixtures

/// Deterministic random numbers, so a failing layout can be reproduced.
private struct SplitMix64 {
    var state: UInt64
    init(_ seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func uniform(_ lo: Double, _ hi: Double) -> Double {
        lo + (hi - lo) * Double(next() >> 11) / Double(1 << 53)
    }
}

/// Speech-like audio: tone bursts of 2 to 9 s with a syllable-rate wobble, separated by
/// 0.35 to 1.2 s of digital silence.
private struct SpeechLike {
    struct Span {
        let start: Double
        let end: Double
        let freq: Double
        let amp: Double
    }

    let seconds: Double
    let spans: [Span]

    init(seconds: Double, seed: UInt64) {
        var rng = SplitMix64(seed)
        var spans: [Span] = []
        var t = rng.uniform(0.2, 0.6)
        while t < seconds - 1.0 {
            let end = min(seconds - 0.4, t + rng.uniform(2.0, 9.0))
            spans.append(Span(start: t, end: end, freq: rng.uniform(140, 320), amp: rng.uniform(0.15, 0.45)))
            t = end + rng.uniform(0.35, 1.2)
        }
        self.seconds = seconds
        self.spans = spans
    }

    /// The silent gaps, including the lead-in and the tail.
    var pauses: [(start: Double, end: Double)] {
        var out: [(Double, Double)] = []
        var t = 0.0
        for s in spans {
            out.append((t, s.start))
            t = s.end
        }
        out.append((t, seconds))
        return out
    }

    func sampleCount(rate: Int) -> Int { Int(seconds * Double(rate)) }

    /// Samples `from ..< from + count` at `rate`, in -1...1.
    func render(rate: Int, from: Int, count: Int) -> [Float] {
        var out = [Float](repeating: 0, count: count)
        let r = Double(rate)
        let to = from + count
        // First span that could overlap.
        var lo = 0
        var hi = spans.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if Int(spans[mid].end * r) <= from { lo = mid + 1 } else { hi = mid }
        }
        var k = lo
        while k < spans.count {
            let s = spans[k]
            let a = max(from, Int(s.start * r))
            let b = min(to, Int(s.end * r))
            if Int(s.start * r) >= to { break }
            if b > a {
                let n = b - a
                // Tone with a harmonic, wobbling at ~4 Hz like syllables, faded in and out over 10 ms.
                let t0 = Float(Double(a) / r)
                let dt = Float(1 / r)
                let times = vDSP.ramp(withInitialValue: t0, increment: dt, count: n)
                let w = Float(2 * Double.pi * s.freq)
                var tone = vForce.sin(vDSP.multiply(w, times))
                let harmonic = vForce.sin(vDSP.multiply(w * 2.3, times))
                tone = vDSP.add(multiplication: (harmonic, 0.4), tone)
                let wobble = vDSP.add(0.6, vDSP.multiply(0.4, vForce.sin(vDSP.multiply(Float(2 * Double.pi * 4.1), times))))
                tone = vDSP.multiply(tone, wobble)
                tone = vDSP.multiply(Float(s.amp), tone)
                // 10 ms fades, so the edges of each burst do not click.
                let fade = 0.01
                let fadeN = min(n, Int(fade * r) + 1)
                for i in 0..<fadeN {
                    let e = Double(a + i) / r - s.start
                    if e < fade { tone[i] *= Float(max(0, e / fade)) }
                }
                for i in (n - fadeN)..<n {
                    let e = s.end - Double(a + i) / r
                    if e < fade { tone[i] *= Float(max(0, e / fade)) }
                }
                out.replaceSubrange((a - from)..<(b - from), with: tone)
            }
            k += 1
        }
        return out
    }

    func renderPCM16(from: Int, count: Int) -> [Int16] {
        // Peaks stay below 0.65, so nothing here needs clamping.
        let scaled = vDSP.multiply(32_767, render(rate: 16_000, from: from, count: count))
        var out = [Int16](repeating: 0, count: count)
        vDSP.convertElements(of: scaled, to: &out, rounding: .towardNearestInteger)
        return out
    }

    /// Whether `seconds` lies inside a pause, at least `margin` from its edges.
    func isInPause(_ t: Double, margin: Double) -> Bool {
        pauses.contains { t >= $0.start + margin && t <= $0.end - margin }
    }
}

private final class TempFolder {
    let url: URL
    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ponder-file-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    func file(_ name: String) -> URL { url.appendingPathComponent(name) }
    deinit { try? FileManager.default.removeItem(at: url) }
}

private enum Fixtures {
    /// 16 kHz mono 16-bit WAV, written a second at a time, so the bytes after the 44-byte header
    /// are exactly `signal.renderPCM16`.
    static func writeWAV16k(_ signal: SpeechLike, to url: URL) throws {
        let total = signal.sampleCount(rate: 16_000)
        FileManager.default.createFile(atPath: url.path, contents: WAVFile.header(pcmByteCount: total * 2))
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        var at = 0
        while at < total {
            let n = min(16_000 * 10, total - at)
            let samples = signal.renderPCM16(from: at, count: n)
            try handle.write(contentsOf: samples.withUnsafeBytes { Data($0) })
            at += n
        }
    }

    /// Any format AVAudioFile writes, chosen by `settings` and the extension. `channel` picks
    /// which channel of a stereo file carries the signal (nil: both).
    static func writeWithAVAudioFile(
        _ signal: SpeechLike,
        to url: URL,
        settings: [String: Any],
        rate: Int,
        channels: Int,
        channel: Int? = nil
    ) throws {
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: AVAudioChannelCount(channels))!
        let total = signal.sampleCount(rate: rate)
        let block = rate * 5
        var at = 0
        while at < total {
            let n = min(block, total - at)
            let mono = signal.render(rate: rate, from: at, count: n)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n))!
            buffer.frameLength = AVAudioFrameCount(n)
            for c in 0..<channels {
                let dst = buffer.floatChannelData![c]
                if channel == nil || channel == c {
                    mono.withUnsafeBufferPointer { dst.update(from: $0.baseAddress!, count: n) }
                } else {
                    dst.update(repeating: 0, count: n)
                }
            }
            try file.write(from: buffer)
            at += n
        }
    }

    static func aac(rate: Int, channels: Int) -> [String: Any] {
        [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: channels,
            AVEncoderBitRateKey: 48_000 * channels,
        ]
    }

    static func lpcm(rate: Int, channels: Int, bits: Int = 16, bigEndian: Bool = false) -> [String: Any] {
        [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: bits,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: bigEndian,
        ]
    }

    /// Rewraps an existing file's tracks in another container without re-encoding.
    static func export(_ source: URL, to url: URL, as type: AVFileType) async throws {
        let asset = AVURLAsset(url: source)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw XCTSkip("no passthrough export")
        }
        session.outputURL = url
        session.outputFileType = type
        await session.export()
        if session.status != .completed {
            throw session.error ?? NSError(domain: "export", code: 1)
        }
    }

    /// A one-second Motion JPEG movie with no audio track.
    static func writeVideoOnly(to url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.jpeg,
            AVVideoWidthKey: 64,
            AVVideoHeightKey: 64,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 64,
            kCVPixelBufferHeightKey as String: 64,
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for i in 0..<10 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            var pixelBuffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &pixelBuffer)
            _ = adaptor.append(pixelBuffer!, withPresentationTime: CMTime(value: Int64(i), timescale: 10))
        }
        input.markAsFinished()
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? NSError(domain: "writer", code: 1) }
    }
}

/// Memory the process is charged for, as Activity Monitor shows it.
private func physFootprint() -> Int {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return kr == KERN_SUCCESS ? Int(info.phys_footprint) : 0
}

/// The samples of a WAV that `Fixtures.writeWAV16k` wrote, straight from its bytes.
private func wavSamples(_ url: URL) throws -> [Int16] {
    let data = try Data(contentsOf: url).dropFirst(WAVFile.headerSize)
    return data.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
}

private func decodeAll(_ url: URL) async throws -> [Int16] {
    let decoder = try await AudioFileDecoder.open(url)
    var all: [Int16] = []
    while let chunk = try decoder.nextChunk() { all.append(contentsOf: chunk) }
    return all
}

private func rms(_ samples: ArraySlice<Int16>) -> Double {
    guard !samples.isEmpty else { return 0 }
    let sum = samples.reduce(0.0) { $0 + Double($1) * Double($1) }
    return (sum / Double(samples.count)).squareRoot() / 32_768
}

/// Records what a fake backend was sent.
private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _pieces: [(index: Int, start: Int, count: Int)] = []
    private var _attempts = 0
    private var _peakFootprint = 0

    func record(_ piece: FilePiece) {
        lock.lock(); defer { lock.unlock() }
        _pieces.append((piece.index, piece.startSample, piece.sampleCount))
    }
    func attempt() -> Int {
        lock.lock(); defer { lock.unlock() }
        _attempts += 1
        return _attempts
    }
    private var _footprints: [Int] = []

    func sampleFootprint() {
        let now = physFootprint()
        lock.lock(); defer { lock.unlock() }
        _peakFootprint = max(_peakFootprint, now)
        _footprints.append(now)
    }

    /// How much more the job held near its end than near its start. Zero growth means memory does
    /// not depend on the file's length; allocator noise moves it by a few pieces' worth.
    var footprintDrift: Int {
        lock.lock(); defer { lock.unlock() }
        let quarter = max(1, _footprints.count / 4)
        return (_footprints.suffix(quarter).max() ?? 0) - (_footprints.prefix(quarter).max() ?? 0)
    }
    var pieces: [(index: Int, start: Int, count: Int)] { lock.lock(); defer { lock.unlock() }; return _pieces }
    var attempts: Int { lock.lock(); defer { lock.unlock() }; return _attempts }
    var peakFootprint: Int { lock.lock(); defer { lock.unlock() }; return _peakFootprint }
}

/// An in-memory source, for tests of the job logic that need no file.
private final class ArraySource: PCMChunkSource {
    let samples: [Int16]
    let chunk: Int
    var at = 0
    var durationMs: Int? { samples.count / 16 }
    init(_ samples: [Int16], chunk: Int = 4_096) {
        self.samples = samples
        self.chunk = chunk
    }
    func nextChunk() throws -> [Int16]? {
        guard at < samples.count else { return nil }
        let end = min(samples.count, at + chunk)
        defer { at = end }
        return Array(samples[at..<end])
    }
    func cancel() {}
}

/// Reference port of `split_at_pauses` from crates/ponder-core/src/segment.rs, on a whole buffer.
private func rustSplitAtPauses(_ samples: [Int16], maxPiece: Int) -> [Range<Int>] {
    let frame = 320
    let pauseFrames = 10
    let len = samples.count
    if len <= maxPiece { return [0..<len] }
    let maxFrames = maxPiece / frame
    if maxFrames < 2 * pauseFrames {
        return stride(from: 0, to: len, by: maxPiece).map { $0..<min($0 + maxPiece, len) }
    }
    var prefix: [Double] = [0]
    var i = 0
    while i < len {
        let end = min(len, i + frame)
        var e = 0.0
        for s in samples[i..<end] {
            let f = Double(s) / 32_768
            e += f * f
        }
        prefix.append(prefix.last! + e)
        i = end
    }
    func stretch(_ f: Int) -> Double { prefix[f + pauseFrames] - prefix[f] }
    var pieces: [Range<Int>] = []
    var start = 0
    while len - start > maxPiece {
        let first = start / frame
        let lo = first + maxFrames / 2
        let hi = first + maxFrames - pauseFrames
        var best = lo
        for f in lo...hi where stretch(f) <= stretch(best) { best = f }
        let cut = (best + pauseFrames / 2) * frame
        pieces.append(start..<cut)
        start = cut
    }
    pieces.append(start..<len)
    return pieces
}

private let noDelays: [Duration] = [.zero, .zero, .zero]

/// Holding the hour's PCM would show as ~86 MB more in the last quarter than in the first.
private let maxDrift = 30_000_000

// MARK: - Formatting

final class FileTranscriptionFormatTests: XCTestCase {
    func testClockAndPosition() {
        XCTAssertEqual(FileTranscription.clock(0), "0:00")
        XCTAssertEqual(FileTranscription.clock(250_400), "4:10")
        XCTAssertEqual(FileTranscription.clock(724_999), "12:04")
        XCTAssertEqual(FileTranscription.clock(3_730_000), "1:02:10")
        XCTAssertEqual(FileTranscription.position(250_400, of: 724_000), "4:10 of 12:04")
        XCTAssertEqual(FileTranscription.position(800_000, of: 724_000), "12:04 of 12:04")
        XCTAssertEqual(FileTranscription.position(250_400, of: nil), "4:10")
    }

    func testJoinUsesBlankLinesAndSkipsSilentPieces() {
        XCTAssertEqual(FileTranscription.join([" First part. ", "", "  \n", "Second part."]), "First part.\n\nSecond part.")
        XCTAssertEqual(FileTranscription.join(["", " "]), "")
    }

    func testWordCount() {
        XCTAssertEqual(FileTranscription.wordCount("one two\n\nthree  four"), 4)
        XCTAssertEqual(FileTranscription.words("one"), "1 word")
        XCTAssertEqual(FileTranscription.words(""), "0 words")
    }

    func testPieceTimeoutGrowsWithLength() {
        XCTAssertLessThan(FileTranscription.pieceTimeout(seconds: 10), FileTranscription.pieceTimeout(seconds: 120))
        XCTAssertGreaterThanOrEqual(FileTranscription.pieceTimeout(seconds: 120), 60)
    }

    func testWithTimeout() async throws {
        let fast = try await FileTranscription.withTimeout(5) { 42 }
        XCTAssertEqual(fast, 42)
        do {
            _ = try await FileTranscription.withTimeout(0.05) {
                try await Task.sleep(for: .seconds(30))
                return 1
            }
            XCTFail("should time out")
        } catch let error as FileTranscriptionError {
            XCTAssertEqual(error, .timedOut(0.05))
        }
    }

    func testFileJobProgress() {
        var job = FileJob(url: URL(fileURLWithPath: "/tmp/standup.m4a"))
        XCTAssertEqual(job.name, "standup.m4a")
        XCTAssertNil(job.fraction)
        job.durationMs = 724_000
        job.positionMs = 250_400
        XCTAssertEqual(job.positionText, "4:10 of 12:04")
        XCTAssertEqual(job.fraction!, 250_400.0 / 724_000.0, accuracy: 1e-9)
    }
}

// MARK: - Splitting

final class PauseSplitterTests: XCTestCase {
    private func stream(_ samples: [Int16], maxPiece: Int, chunks: [Int]) -> [PauseSplitter.Piece] {
        var splitter = PauseSplitter(maxPiece: maxPiece)
        var pieces: [PauseSplitter.Piece] = []
        var at = 0
        var k = 0
        while at < samples.count {
            let n = min(chunks[k % chunks.count], samples.count - at)
            pieces += splitter.append(Array(samples[at..<(at + n)]))
            at += n
            k += 1
        }
        if let last = splitter.finish() { pieces.append(last) }
        return pieces
    }

    func testStreamingMakesTheSameCutsAsTheRustRule() {
        let maxPiece = 30 * 16_000
        var noise = SplitMix64(7)
        let signals: [[Int16]] = [
            SpeechLike(seconds: 200, seed: 1).renderPCM16(from: 0, count: 200 * 16_000),
            // Continuous sound with no pause at all.
            (0..<(95 * 16_000 + 123)).map { _ in Int16(Int(noise.next() % 20_000) - 10_000) },
            // Digital silence: every stretch ties, so the latest possible cut wins.
            [Int16](repeating: 0, count: 100 * 16_000),
            // Fits in one piece.
            SpeechLike(seconds: 20, seed: 2).renderPCM16(from: 0, count: 20 * 16_000),
        ]
        for samples in signals {
            let expected = rustSplitAtPauses(samples, maxPiece: maxPiece)
            for chunks in [[4_096], [1, 999, 160_000], [maxPiece + 7]] {
                let pieces = stream(samples, maxPiece: maxPiece, chunks: chunks)
                XCTAssertEqual(pieces.map { $0.start..<$0.end }, expected, "chunks \(chunks)")
                XCTAssertEqual(pieces.flatMap(\.samples), samples, "every sample once, in order")
            }
        }
    }

    func testTinyLimitFallsBackToFixedCuts() {
        let samples = [Int16](repeating: 600, count: 1_000)
        let pieces = stream(samples, maxPiece: 300, chunks: [64])
        XCTAssertEqual(pieces.map(\.samples.count), [300, 300, 300, 100])
        XCTAssertEqual(pieces.map { $0.start..<$0.end }, rustSplitAtPauses(samples, maxPiece: 300))
    }

    func testCutsLandInPausesLikeTheRustTest() {
        // 56 s of "speech" broken by 0.4 s pauses every 7 s; the case from segment.rs.
        let pauses = (1..<8).map { Double($0) * 7.0 }
        var samples = [Int16](repeating: 0, count: 56 * 16_000)
        var t = 0.0
        for p in pauses + [56.0] {
            for i in Int(t * 16_000)..<Int(p * 16_000) {
                samples[i] = Int16(9_000 * sin(Double(i) * 0.07))
            }
            t = p + 0.4
        }
        let pieces = stream(samples, maxPiece: 30 * 16_000, chunks: [4_096])
        XCTAssertGreaterThanOrEqual(pieces.count, 2)
        for piece in pieces.dropFirst() {
            let at = Double(piece.start) / 16_000
            XCTAssertTrue(pauses.contains { at >= $0 && at <= $0 + 0.4 }, "cut at \(at) s is not in a pause")
        }
    }
}

// MARK: - Decoding

final class AudioFileDecoderTests: XCTestCase {
    private let signal = SpeechLike(seconds: 30, seed: 11)

    /// The decoded audio is as long as the signal and loud only where the signal is.
    private func assertMatchesSignal(_ url: URL, tolerance: Double = 0.06, file: StaticString = #filePath, line: UInt = #line) async throws {
        let samples = try await decodeAll(url)
        let seconds = Double(samples.count) / 16_000
        XCTAssertEqual(seconds, signal.seconds, accuracy: tolerance, "length of \(url.lastPathComponent)", file: file, line: line)
        for span in signal.spans.prefix(3) {
            let mid = Int((span.start + span.end) / 2 * 16_000)
            XCTAssertGreaterThan(rms(samples[mid..<(mid + 1_600)]), 0.03, "speech in \(url.lastPathComponent)", file: file, line: line)
        }
        for pause in signal.pauses.dropFirst().prefix(3) where pause.end - pause.start > 0.3 {
            let mid = Int((pause.start + pause.end) / 2 * 16_000)
            XCTAssertLessThan(rms(samples[(mid - 800)..<(mid + 800)]), 0.003, "pause in \(url.lastPathComponent)", file: file, line: line)
        }
    }

    func testWAV16kMonoIsBitExact() async throws {
        let dir = try TempFolder()
        let url = dir.file("take.wav")
        try Fixtures.writeWAV16k(signal, to: url)
        let samples = try await decodeAll(url)
        let expected = try wavSamples(url)
        XCTAssertEqual(expected.count, signal.sampleCount(rate: 16_000))
        XCTAssertEqual(samples.count, expected.count)
        let firstDifference = zip(samples, expected).enumerated().first { $0.element.0 != $0.element.1 }
        XCTAssertNil(firstDifference.map { "sample \($0.offset): \($0.element.0) instead of \($0.element.1)" })
        let decoder = try await AudioFileDecoder.open(url)
        XCTAssertEqual(decoder.durationMs, 30_000)
    }

    func testCommonFormatsDecodeTo16kMono() async throws {
        let dir = try TempFolder()
        let cases: [(String, [String: Any], Int, Int)] = [
            ("stereo-44k.wav", Fixtures.lpcm(rate: 44_100, channels: 2), 44_100, 2),
            ("meeting.aiff", Fixtures.lpcm(rate: 48_000, channels: 1, bigEndian: true), 48_000, 1),
            ("memo.caf", Fixtures.lpcm(rate: 22_050, channels: 1), 22_050, 1),
            ("standup.m4a", Fixtures.aac(rate: 48_000, channels: 2), 48_000, 2),
        ]
        for (name, settings, rate, channels) in cases {
            let url = dir.file(name)
            try Fixtures.writeWithAVAudioFile(signal, to: url, settings: settings, rate: rate, channels: channels)
            try await assertMatchesSignal(url)
        }
    }

    func testFLAC() async throws {
        let dir = try TempFolder()
        let url = dir.file("lecture.flac")
        do {
            try Fixtures.writeWithAVAudioFile(
                signal, to: url,
                settings: [AVFormatIDKey: kAudioFormatFLAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1],
                rate: 44_100, channels: 1
            )
        } catch {
            throw XCTSkip("This Mac cannot write FLAC to test with: \(error)")
        }
        try await assertMatchesSignal(url)
    }

    func testAudioOfVideoContainers() async throws {
        let dir = try TempFolder()
        let m4a = dir.file("source.m4a")
        try Fixtures.writeWithAVAudioFile(signal, to: m4a, settings: Fixtures.aac(rate: 44_100, channels: 1), rate: 44_100, channels: 1)
        for (name, type) in [("call.mov", AVFileType.mov), ("call.mp4", .mp4), ("call.m4v", .m4v)] {
            let url = dir.file(name)
            do {
                try await Fixtures.export(m4a, to: url, as: type)
            } catch where type == .m4v {
                print("skipping m4v: passthrough export of audio-only m4v failed: \(error)")
                continue
            }
            try await assertMatchesSignal(url)
        }
    }

    func testStereoIsMixedDownNotHalved() async throws {
        // A call recorded with each side on its own channel: neither side may be lost.
        let dir = try TempFolder()
        let span = signal.spans[0]
        let mid = Int((span.start + span.end) / 2 * 16_000)
        let mono = signal.renderPCM16(from: mid, count: 1_600)
        let reference = rms(mono[...])
        for channel in [0, 1, nil] as [Int?] {
            let url = dir.file("side-\(channel.map(String.init) ?? "both").wav")
            try Fixtures.writeWithAVAudioFile(signal, to: url, settings: Fixtures.lpcm(rate: 48_000, channels: 2), rate: 48_000, channels: 2, channel: channel)
            let samples = try await decodeAll(url)
            let level = rms(samples[mid..<(mid + 1_600)])
            print("stereo, signal on channel \(channel.map(String.init) ?? "both"): level \(level / reference) of mono")
            // One side alone comes through at half level; both together at full level, unclipped.
            XCTAssertEqual(level / reference, channel == nil ? 1.0 : 0.5, accuracy: 0.05, "channel \(channel.map(String.init) ?? "both")")
        }
    }

    func testUnreadableFilesGetClearErrors() async throws {
        let dir = try TempFolder()

        let ogg = dir.file("podcast.ogg")
        try Data("OggS".utf8 + (0..<4_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }).write(to: ogg)
        await assertOpenFails(ogg, .unsupported("podcast.ogg"))

        let text = dir.file("notes.txt")
        try Data("not audio".utf8).write(to: text)
        await assertOpenFails(text, .unsupported("notes.txt"))

        let folder = dir.file("Recordings")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        await assertOpenFails(folder, .folder("Recordings"))

        await assertOpenFails(dir.file("gone.m4a"), .missing("gone.m4a"))

        let video = dir.file("screen.mov")
        try await Fixtures.writeVideoOnly(to: video)
        await assertOpenFails(video, .noAudio("screen.mov"))

        for error in [FileTranscriptionError.unsupported("podcast.ogg"), .noAudio("screen.mov")] {
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }
    }

    func testEmptyAudioEndsWithNoAudio() async throws {
        let dir = try TempFolder()
        let url = dir.file("empty.wav")
        try WAVFile.data(fromPCM16: Data()).write(to: url)
        let result = await FileTranscriber().transcribe(file: url) { _ in
            XCTFail("nothing to send")
            return FilePieceText(text: "", backend: "fake", inferMs: 0)
        }
        guard case .failed(let error) = result.ending else { return XCTFail("expected a failure, got \(result.ending)") }
        let known = error as? FileTranscriptionError
        XCTAssertTrue(known == .noAudio("empty.wav") || known == .unsupported("empty.wav"), "\(error)")
    }

    private func assertOpenFails(_ url: URL, _ expected: FileTranscriptionError, line: UInt = #line) async {
        do {
            _ = try await AudioFileDecoder.open(url)
            XCTFail("\(url.lastPathComponent) should not open", line: line)
        } catch {
            XCTAssertEqual(error as? FileTranscriptionError, expected, line: line)
        }
    }
}

// MARK: - Whole jobs

final class FileTranscriberTests: XCTestCase {
    private let maxPiece = FileTranscription.maxPieceSamples

    /// Checks the pieces a job sent: contiguous from 0, each within the limit, every cut but the
    /// last in the back half of its span and inside a pause of `signal`.
    private func assertPieces(
        _ pieces: [(index: Int, start: Int, count: Int)],
        cover total: Int,
        signal: SpeechLike,
        cutMargin: Double,
        line: UInt = #line
    ) {
        XCTAssertEqual(pieces.map(\.index), Array(0..<pieces.count), line: line)
        var next = 0
        for (i, p) in pieces.enumerated() {
            XCTAssertEqual(p.start, next, "piece \(i) starts where the last ended", line: line)
            XCTAssertLessThanOrEqual(p.count, maxPiece, line: line)
            if i < pieces.count - 1 {
                XCTAssertGreaterThan(p.count, maxPiece / 2, "cut in the back half", line: line)
                let cut = Double(p.start + p.count) / 16_000
                XCTAssertTrue(signal.isInPause(cut, margin: cutMargin), "cut at \(cut) s is not in a pause", line: line)
            }
            next = p.start + p.count
        }
        XCTAssertEqual(next, total, "pieces reach the end", line: line)
    }

    func testWAVJobCoversEverySampleCutsAtPausesAndJoins() async throws {
        let signal = SpeechLike(seconds: 9 * 60 + 17, seed: 21)
        let dir = try TempFolder()
        let url = dir.file("standup.wav")
        try Fixtures.writeWAV16k(signal, to: url)
        let expected = try wavSamples(url)
        let recorder = Recorder()
        let progress = ProgressLog()

        let result = await FileTranscriber().transcribe(file: url, transcribe: { piece in
            recorder.record(piece)
            let sent = piece.pcm16.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
            XCTAssertEqual(sent, Array(expected[piece.startSample..<(piece.startSample + piece.sampleCount)]))
            // The third piece is silence as far as the backend is concerned.
            let text = piece.index == 2 ? "" : "Piece \(piece.index)."
            return FilePieceText(text: text, backend: "fake", inferMs: 10)
        }, progress: { progress.add($0) })

        XCTAssertTrue(result.isComplete, "\(result.ending)")
        let pieces = recorder.pieces
        XCTAssertGreaterThanOrEqual(pieces.count, 5)
        assertPieces(pieces, cover: expected.count, signal: signal, cutMargin: 0.099)
        let spoken = pieces.map(\.index).filter { $0 != 2 }.map { "Piece \($0)." }
        XCTAssertEqual(result.text, spoken.joined(separator: "\n\n"))
        XCTAssertEqual(result.pieces, pieces.count)
        XCTAssertEqual(result.inferMs, 10 * pieces.count)
        XCTAssertEqual(result.durationMs, 557_000)
        XCTAssertEqual(result.transcribedMs, 557_000)

        let positions = progress.items.map(\.positionMs)
        XCTAssertEqual(positions.first, 0)
        XCTAssertEqual(positions.last, 557_000)
        XCTAssertEqual(positions, positions.sorted())
        XCTAssertEqual(progress.items.last?.durationMs, 557_000)
        XCTAssertEqual(progress.items.last?.text, result.text)
    }

    func testFailedPieceIsRetried() async {
        let samples = SpeechLike(seconds: 300, seed: 3).renderPCM16(from: 0, count: 300 * 16_000)
        let count = rustSplitAtPauses(samples, maxPiece: maxPiece).count
        XCTAssertGreaterThanOrEqual(count, 3)
        let recorder = Recorder()
        let transcriber = FileTranscriber(retryDelays: noDelays)
        let result = await transcriber.run(ArraySource(samples), name: "x.wav") { piece in
            let attempt = recorder.attempt()
            // The second piece fails twice before it goes through.
            if piece.index == 1 && (attempt == 2 || attempt == 3) {
                throw URLError(.timedOut)
            }
            recorder.record(piece)
            return FilePieceText(text: "p\(piece.index)", backend: "fake", inferMs: 1)
        }
        XCTAssertTrue(result.isComplete)
        XCTAssertEqual(result.text, (0..<count).map { "p\($0)" }.joined(separator: "\n\n"))
        XCTAssertEqual(recorder.attempts, count + 2)
        XCTAssertEqual(recorder.pieces.map(\.index), Array(0..<count))
    }

    func testPieceThatKeepsFailingStopsTheJobAndKeepsEarlierText() async {
        let samples = SpeechLike(seconds: 400, seed: 4).renderPCM16(from: 0, count: 400 * 16_000)
        let recorder = Recorder()
        let transcriber = FileTranscriber(retryDelays: noDelays)
        let result = await transcriber.run(ArraySource(samples), name: "x.wav") { piece in
            _ = recorder.attempt()
            if piece.index == 2 { throw TranscriptionError.httpError(500, "boom") }
            recorder.record(piece)
            return FilePieceText(text: "p\(piece.index)", backend: "fake", inferMs: 1)
        }
        guard case .failed(let error) = result.ending else { return XCTFail("expected failure") }
        XCTAssertTrue(error.localizedDescription.contains("500"))
        XCTAssertEqual(result.text, "p0\n\np1")
        XCTAssertEqual(recorder.attempts, 2 + 4, "two pieces, then four tries of the third")
        let done = recorder.pieces
        XCTAssertEqual(result.transcribedMs, (done[1].start + done[1].count) / 16)
        XCTAssertEqual(result.durationMs, 400_000, "the declared length")
    }

    func testCancellingKeepsTheTextSoFar() async {
        let samples = SpeechLike(seconds: 600, seed: 5).renderPCM16(from: 0, count: 600 * 16_000)
        let recorder = Recorder()
        let job = Task {
            await FileTranscriber().run(ArraySource(samples), name: "x.wav") { piece in
                if piece.index == 2 {
                    // The user presses Cancel while this piece is in flight.
                    withUnsafeCurrentTask { $0?.cancel() }
                    try await Task.sleep(for: .seconds(60))
                }
                recorder.record(piece)
                return FilePieceText(text: "p\(piece.index)", backend: "fake", inferMs: 1)
            }
        }
        let result = await job.value
        guard case .cancelled = result.ending else { return XCTFail("expected cancel, got \(result.ending)") }
        XCTAssertEqual(result.text, "p0\n\np1")
        XCTAssertEqual(recorder.pieces.count, 2)
    }

    func testCancellingDuringARetryWaitStopsAtOnce() async {
        let samples = SpeechLike(seconds: 300, seed: 6).renderPCM16(from: 0, count: 300 * 16_000)
        let transcriber = FileTranscriber(retryDelays: [.seconds(60)])
        let start = ContinuousClock.now
        let job = Task {
            await transcriber.run(ArraySource(samples), name: "x.wav") { piece in
                if piece.index == 1 {
                    withUnsafeCurrentTask { $0?.cancel() }
                    throw URLError(.cannotConnectToHost)
                }
                return FilePieceText(text: "p\(piece.index)", backend: "fake", inferMs: 1)
            }
        }
        let result = await job.value
        guard case .cancelled = result.ending else { return XCTFail("expected cancel, got \(result.ending)") }
        XCTAssertEqual(result.text, "p0")
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(10))
    }

    // MARK: Hour-long files

    func testHourLongWAVStaysInBoundedMemoryAndCoversEverySample() async throws {
        let signal = SpeechLike(seconds: 3_600, seed: 60)
        let dir = try TempFolder()
        let url = dir.file("all-hands.wav")
        try Fixtures.writeWAV16k(signal, to: url)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        let recorder = Recorder()
        let baseline = physFootprint()
        let result = await FileTranscriber().transcribe(file: url) { piece in
            recorder.record(piece)
            recorder.sampleFootprint()
            // Compare with the file's own bytes: every sample sent once, in order. The pool keeps
            // this check's own reads from counting against the job's memory.
            try autoreleasepool {
                try handle.seek(toOffset: UInt64(WAVFile.headerSize + piece.startSample * 2))
                let onDisk = try handle.read(upToCount: piece.pcm16.count)
                XCTAssertEqual(onDisk, piece.pcm16, "piece \(piece.index)")
            }
            return FilePieceText(text: "w\(piece.index)", backend: "fake", inferMs: 1)
        }
        XCTAssertTrue(result.isComplete, "\(result.ending)")
        XCTAssertEqual(result.durationMs, 3_600_000)
        assertPieces(recorder.pieces, cover: signal.sampleCount(rate: 16_000), signal: signal, cutMargin: 0.099)
        // The whole hour is 115 MB as PCM16; the job may hold a piece or two of 3.8 MB.
        let grew = recorder.peakFootprint - baseline
        print("hour-long WAV: \(recorder.pieces.count) pieces, footprint grew \(grew / 1_000_000) MB, drift \(recorder.footprintDrift / 1_000_000) MB")
        XCTAssertLessThan(grew, 60_000_000)
        XCTAssertLessThan(recorder.footprintDrift, maxDrift, "memory must not grow with the file")
    }

    func testHourLongM4AStaysInBoundedMemoryAndCutsAtPauses() async throws {
        let signal = SpeechLike(seconds: 3_600, seed: 61)
        let dir = try TempFolder()
        let url = dir.file("all-hands.m4a")
        let encodeStart = ContinuousClock.now
        try Fixtures.writeWithAVAudioFile(signal, to: url, settings: Fixtures.aac(rate: 44_100, channels: 1), rate: 44_100, channels: 1)
        let encoded = ContinuousClock.now - encodeStart

        let recorder = Recorder()
        let baseline = physFootprint()
        let start = ContinuousClock.now
        let result = await FileTranscriber().transcribe(file: url) { piece in
            recorder.record(piece)
            recorder.sampleFootprint()
            return FilePieceText(text: "w\(piece.index)", backend: "fake", inferMs: 1)
        }
        let elapsed = ContinuousClock.now - start
        XCTAssertTrue(result.isComplete, "\(result.ending)")
        let total = recorder.pieces.last.map { $0.start + $0.count } ?? 0
        XCTAssertEqual(Double(total) / 16_000, 3_600, accuracy: 0.1)
        // AAC smears a few milliseconds of sound into the pauses; the cut must still sit well inside.
        assertPieces(recorder.pieces, cover: total, signal: signal, cutMargin: 0.03)
        XCTAssertEqual(result.text.components(separatedBy: "\n\n").count, recorder.pieces.count)
        let grew = recorder.peakFootprint - baseline
        print("hour-long m4a: encoded in \(encoded), decoded and split in \(elapsed), \(recorder.pieces.count) pieces, footprint grew \(grew / 1_000_000) MB, drift \(recorder.footprintDrift / 1_000_000) MB")
        XCTAssertLessThan(grew, 60_000_000)
        XCTAssertLessThan(recorder.footprintDrift, maxDrift, "memory must not grow with the file")
    }
}

private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _items: [FileTranscriptionProgress] = []
    func add(_ item: FileTranscriptionProgress) {
        lock.lock(); defer { lock.unlock() }
        _items.append(item)
    }
    var items: [FileTranscriptionProgress] { lock.lock(); defer { lock.unlock() }; return _items }
}

// MARK: - History entries for files

final class FileEntryTests: XCTestCase {
    private func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    func testDictationEntriesFromBeforeFilesStillLoad() throws {
        let json = """
        [{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","timestamp":"2026-12-01T10:00:00Z","text":"hello",
          "backend":"ai","totalMs":120,"inferMs":60,"networkMs":40,"audioDurationMs":1500,
          "audioFileName":"6F9619FF-8B86-D011-B42D-00C04FC964FF.wav","audioBytes":48044}]
        """
        let entries = try decoder().decode([TranscriptEntry].self, from: Data(json.utf8))
        XCTAssertEqual(entries.count, 1)
        XCTAssertFalse(entries[0].isFile)
        XCTAssertFalse(entries[0].isIncomplete)
        XCTAssertEqual(entries[0].preview, "hello")
    }

    func testFileEntryRoundTripsAndPreviewsCheaply() throws {
        let paragraph = String(repeating: "word ", count: 200).trimmingCharacters(in: .whitespaces)
        let text = Array(repeating: paragraph, count: 50).joined(separator: "\n\n")
        let entry = TranscriptEntry(
            timestamp: Date(timeIntervalSince1970: 1_800_000_000),
            text: text,
            backend: "ai",
            totalMs: 41_000,
            inferMs: 8_000,
            networkMs: 0,
            audioDurationMs: 3_600_000,
            cleanupMode: "fast",
            sourceFileName: "all-hands.m4a",
            incompleteAtMs: 1_440_000
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoded = try decoder().decode([TranscriptEntry].self, from: encoder.encode([entry]))
        XCTAssertEqual(decoded, [entry])
        XCTAssertTrue(decoded[0].isFile)
        XCTAssertTrue(decoded[0].isIncomplete)
        XCTAssertFalse(decoded[0].hasAudio)
        XCTAssertEqual(decoded[0].audioBudgetBytes, 0, "a file entry never counts against the audio budget")
        XCTAssertLessThanOrEqual(entry.preview.count, 600)
        XCTAssertFalse(entry.preview.contains("\n"))
    }
}
