import Foundation

/// A plain RIFF/WAVE container around the 16 kHz mono 16-bit PCM that `AudioRecorder` produces,
/// so saved dictations play in Finder and can be posted straight to `/v1/transcribe`.
enum WAVFile {
    static let headerSize = 44
    static let sampleRate: UInt32 = 16_000
    static let channels: UInt16 = 1
    static let bitsPerSample: UInt16 = 16

    /// The 44-byte canonical header for `pcmByteCount` bytes of sample data.
    static func header(pcmByteCount: Int) -> Data {
        let dataSize = UInt32(clamping: max(0, pcmByteCount))
        let blockAlign = channels * (bitsPerSample / 8)
        let byteRate = sampleRate * UInt32(blockAlign)

        var data = Data(capacity: headerSize)
        data.append(contentsOf: Array("RIFF".utf8))
        appendLE(dataSize &+ 36, to: &data)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        appendLE(UInt32(16), to: &data) // PCM fmt chunk size
        appendLE(UInt16(1), to: &data) // format: linear PCM
        appendLE(channels, to: &data)
        appendLE(sampleRate, to: &data)
        appendLE(byteRate, to: &data)
        appendLE(blockAlign, to: &data)
        appendLE(bitsPerSample, to: &data)
        data.append(contentsOf: Array("data".utf8))
        appendLE(dataSize, to: &data)
        return data
    }

    /// Header plus samples. A trailing odd byte (never produced by the recorder) is dropped so the
    /// data chunk always holds whole 16-bit samples.
    static func data(fromPCM16 pcm: Data) -> Data {
        let usable = pcm.count - (pcm.count % 2)
        var out = header(pcmByteCount: usable)
        out.reserveCapacity(headerSize + usable)
        out.append(pcm.prefix(usable))
        return out
    }

    private static func appendLE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }
}

/// The rules for what History keeps, separate from any disk access so they can be tested.
enum HistoryRetention {
    /// Entries newer than `cutoff`, at most `maxEntries` of them (newest kept), with audio removed
    /// from the oldest entries until the remaining audio fits in `audioBudgetBytes`.
    /// The transcript of an entry that loses its audio is kept.
    static func prune(
        _ entries: [TranscriptEntry],
        cutoff: Date,
        maxEntries: Int,
        audioBudgetBytes: Int
    ) -> [TranscriptEntry] {
        var kept = entries.filter { $0.timestamp >= cutoff }
        if kept.count > maxEntries {
            kept.removeLast(kept.count - maxEntries)
        }
        let overBudget = entriesOverAudioBudget(kept, budgetBytes: audioBudgetBytes)
        guard !overBudget.isEmpty else { return kept }
        return kept.map { overBudget.contains($0.id) ? $0.withoutAudio() : $0 }
    }

    /// IDs of entries whose audio must go so the newest audio fits in the budget. Walks from newest
    /// to oldest; once one recording does not fit, it and every older recording are dropped, so
    /// audio is always lost oldest first and never leaves gaps in the newest takes.
    static func entriesOverAudioBudget(_ entries: [TranscriptEntry], budgetBytes: Int) -> Set<UUID> {
        let withAudio = entries.filter(\.hasAudio).sorted { $0.timestamp > $1.timestamp }
        var total = 0
        var overflowing = false
        var result: Set<UUID> = []
        for entry in withAudio {
            if !overflowing {
                let next = total + entry.audioBudgetBytes
                if next <= budgetBytes {
                    total = next
                    continue
                }
                overflowing = true
            }
            result.insert(entry.id)
        }
        return result
    }

    /// Audio files referenced by `old` but no longer by `new`, which are safe to delete once `new`
    /// has been written to disk.
    static func releasedAudio(old: [TranscriptEntry], new: [TranscriptEntry]) -> [String] {
        let stillReferenced = Set(new.compactMap(\.audioFileName))
        return old.compactMap(\.audioFileName).filter { !stillReferenced.contains($0) }
    }

    /// Total bytes of audio referenced by `entries`.
    static func totalAudioBytes(_ entries: [TranscriptEntry]) -> Int {
        entries.reduce(0) { $0 + $1.audioBudgetBytes }
    }

    /// The audio file name for an entry. Only names of this shape are ever swept from `recordings/`.
    static func audioFileName(for id: UUID) -> String {
        "\(id.uuidString).wav"
    }

    static func isAudioFileName(_ name: String) -> Bool {
        name.lowercased().hasSuffix(".wav")
    }
}
