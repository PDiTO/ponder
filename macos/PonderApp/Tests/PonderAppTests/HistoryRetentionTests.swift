import AVFoundation
import Foundation
import XCTest
@testable import PonderApp

final class WAVFileTests: XCTestCase {
    private func le32(_ d: Data, _ at: Int) -> UInt32 {
        d[at..<(at + 4)].enumerated().reduce(0) { $0 | UInt32($1.element) << (8 * UInt32($1.offset)) }
    }

    private func le16(_ d: Data, _ at: Int) -> UInt16 {
        UInt16(d[at]) | UInt16(d[at + 1]) << 8
    }

    private func ascii(_ d: Data, _ at: Int) -> String {
        String(decoding: d[at..<(at + 4)], as: UTF8.self)
    }

    func testHeaderDescribes16kMono16Bit() {
        let pcm = Data((0..<32_000).map { UInt8($0 % 251) })
        let wav = WAVFile.data(fromPCM16: pcm)

        XCTAssertEqual(wav.count, 44 + pcm.count)
        XCTAssertEqual(ascii(wav, 0), "RIFF")
        XCTAssertEqual(le32(wav, 4), UInt32(36 + pcm.count))
        XCTAssertEqual(ascii(wav, 8), "WAVE")
        XCTAssertEqual(ascii(wav, 12), "fmt ")
        XCTAssertEqual(le32(wav, 16), 16)
        XCTAssertEqual(le16(wav, 20), 1) // linear PCM
        XCTAssertEqual(le16(wav, 22), 1) // mono
        XCTAssertEqual(le32(wav, 24), 16_000)
        XCTAssertEqual(le32(wav, 28), 32_000) // byte rate
        XCTAssertEqual(le16(wav, 32), 2) // block align
        XCTAssertEqual(le16(wav, 34), 16)
        XCTAssertEqual(ascii(wav, 36), "data")
        XCTAssertEqual(le32(wav, 40), UInt32(pcm.count))
        XCTAssertEqual(wav.suffix(from: 44), pcm)
    }

    func testOddTrailingByteIsDropped() {
        let wav = WAVFile.data(fromPCM16: Data([1, 2, 3]))
        XCTAssertEqual(wav.count, 46)
        XCTAssertEqual(le32(wav, 40), 2)
        XCTAssertEqual(Array(wav.suffix(2)), [1, 2])
    }

    func testAVFoundationReadsTheFile() throws {
        let samples = 16_000 // one second
        let pcm = Data(count: samples * 2)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ponder-wav-test-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try WAVFile.data(fromPCM16: pcm).write(to: url)

        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(file.fileFormat.sampleRate, 16_000)
        XCTAssertEqual(file.fileFormat.channelCount, 1)
        XCTAssertEqual(file.length, AVAudioFramePosition(samples))
    }

    func testHeaderSizeConstant() {
        XCTAssertEqual(WAVFile.header(pcmByteCount: 0).count, WAVFile.headerSize)
    }
}

final class HistoryRetentionTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// Newest first, like History. `minutesAgo` sets the timestamp; `bytes` nil means no audio.
    private func entry(_ minutesAgo: Double, bytes: Int? = nil) -> TranscriptEntry {
        let id = UUID()
        return TranscriptEntry(
            id: id,
            timestamp: now.addingTimeInterval(-minutesAgo * 60),
            text: "t",
            backend: "local",
            totalMs: 100,
            inferMs: 50,
            networkMs: 0,
            audioDurationMs: 1000,
            audioFileName: bytes.map { _ in HistoryRetention.audioFileName(for: id) },
            audioBytes: bytes
        )
    }

    func testExpiredEntriesAndTheirAudioAreReleased() {
        let fresh = entry(10, bytes: 100)
        let old = entry(8 * 24 * 60, bytes: 100)
        let entries = [fresh, old]
        let pruned = HistoryRetention.prune(
            entries,
            cutoff: now.addingTimeInterval(-7 * 86_400),
            maxEntries: 2_000,
            audioBudgetBytes: 1_000
        )
        XCTAssertEqual(pruned.map(\.id), [fresh.id])
        XCTAssertEqual(HistoryRetention.releasedAudio(old: entries, new: pruned), [old.audioFileName!])
    }

    func testEntryCapKeepsNewest() {
        let entries = (0..<5).map { entry(Double($0)) }
        let pruned = HistoryRetention.prune(entries, cutoff: .distantPast, maxEntries: 3, audioBudgetBytes: 0)
        XCTAssertEqual(pruned.map(\.id), entries.prefix(3).map(\.id))
    }

    func testBudgetDropsOldestAudioFirstAndKeepsText() {
        let a = entry(1, bytes: 400)
        let b = entry(2, bytes: 400)
        let c = entry(3, bytes: 400)
        let noAudio = entry(4)
        let d = entry(5, bytes: 10)
        let entries = [a, b, c, noAudio, d]

        let pruned = HistoryRetention.prune(entries, cutoff: .distantPast, maxEntries: 2_000, audioBudgetBytes: 1_000)

        XCTAssertEqual(pruned.map(\.id), entries.map(\.id), "every transcript stays")
        XCTAssertEqual(pruned.map(\.hasAudio), [true, true, false, false, false])
        // d would fit on its own, but audio goes strictly oldest first, so it is dropped with c.
        XCTAssertEqual(
            Set(HistoryRetention.releasedAudio(old: entries, new: pruned)),
            [c.audioFileName!, d.audioFileName!]
        )
        XCTAssertEqual(HistoryRetention.totalAudioBytes(pruned), 800)
    }

    func testBudgetUsesTimestampsNotArrayOrder() {
        let older = entry(10, bytes: 600)
        let newer = entry(1, bytes: 600)
        let over = HistoryRetention.entriesOverAudioBudget([older, newer], budgetBytes: 1_000)
        XCTAssertEqual(over, [older.id])
    }

    func testWithinBudgetChangesNothing() {
        let entries = [entry(1, bytes: 500), entry(2, bytes: 500)]
        let pruned = HistoryRetention.prune(entries, cutoff: .distantPast, maxEntries: 2_000, audioBudgetBytes: 1_000)
        XCTAssertEqual(pruned, entries)
        XCTAssertTrue(HistoryRetention.releasedAudio(old: entries, new: pruned).isEmpty)
    }

    func testMissingSizeIsEstimatedFromDuration() {
        var e = entry(1, bytes: 1)
        e.audioBytes = nil
        XCTAssertEqual(e.audioBudgetBytes, 44 + 1000 * 32)
        XCTAssertEqual(e.withoutAudio().audioBudgetBytes, 0)
    }

    func testOnlyWavFilesAreSweepable() {
        XCTAssertTrue(HistoryRetention.isAudioFileName("\(UUID().uuidString).wav"))
        XCTAssertFalse(HistoryRetention.isAudioFileName(".DS_Store"))
        XCTAssertFalse(HistoryRetention.isAudioFileName("notes.txt"))
    }
}

final class TranscriptEntryCodingTests: XCTestCase {
    private func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    func testOldHistoryJSONStillLoads() throws {
        let json = """
        [{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","timestamp":"2026-12-01T10:00:00Z","text":"hello",
          "backend":"ai","totalMs":120,"inferMs":60,"networkMs":40,"audioDurationMs":1500}]
        """
        let entries = try decoder().decode([TranscriptEntry].self, from: Data(json.utf8))
        XCTAssertEqual(entries.count, 1)
        XCTAssertNil(entries[0].rawText)
        XCTAssertNil(entries[0].cleanupMode)
        XCTAssertFalse(entries[0].hasAudio)
    }

    func testNewFieldsRoundTripAndUnknownCleanupModeLoads() throws {
        let entry = TranscriptEntry(
            timestamp: Date(timeIntervalSince1970: 1_800_000_000),
            text: "Send it Wednesday",
            backend: "ai",
            totalMs: 120,
            inferMs: 60,
            networkMs: 40,
            audioDurationMs: 1500,
            rawText: "send it tuesday no wait wednesday",
            cleanupMode: "some-future-mode",
            audioFileName: "x.wav",
            audioBytes: 48_044
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode([entry])
        let decoded = try decoder().decode([TranscriptEntry].self, from: data)
        XCTAssertEqual(decoded, [entry])
    }
}
