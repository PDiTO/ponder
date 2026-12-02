import CoreAudio
import Foundation

/// Ultra-low-latency closed-mic audio recorder backed directly by CoreAudio HAL
/// (`AudioDeviceCreateIOProcID` + `AudioDeviceStart` with 128-frame low-latency buffers).
/// Captures first audio samples in ~52-55 ms (vs ~500 ms for AVAudioEngine) with zero orange mic dot when idle.
final class AudioRecorder: @unchecked Sendable {
    var onLevel: ((Float) -> Void)?

    private let audioQueue = DispatchQueue(label: "dev.pdito.ponder.audio.ctrl", qos: .userInteractive)
    private let lock = NSLock()

    // Protected by `lock`
    private var pcmBuffer = Data()
    private var isRecording = false
    private var generation: UInt64 = 0
    private var sampleRate: Double = 48_000.0
    private var channelsPerFrame: Int = 1
    private var isFloat32: Bool = true
    private var bitsPerChannel: UInt32 = 32
    private var resamplePhase: Double = 0.0
    private var lastSample: Float = 0.0
    private var hasLastSample: Bool = false
    private var lastLevelEmit: CFAbsoluteTime = 0

    // Accessed only on `audioQueue`
    private var preparedDeviceID: AudioDeviceID = kAudioObjectUnknown
    private var preparedDeviceUID: String?
    private var ioProcID: AudioDeviceIOProcID?
    private var isDeviceRunning = false
    private var previousBufferFrameSize: UInt32?
    private var formatListener: AudioObjectPropertyListenerBlock?

    /// Properties that change the IOProc's input format on the bound device without it being
    /// unplugged (Audio MIDI Setup rate change, Bluetooth headset profile switch, pro interface clock).
    private static let formatListenerAddresses = [
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        ),
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        ),
    ]

    static func listInputDevices() -> [AudioDeviceInfo] {
        var propAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &propAddress,
            0,
            nil,
            &dataSize
        ) == noErr else { return [] }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &propAddress,
            0,
            nil,
            &dataSize,
            &deviceIDs
        ) == noErr else { return [] }

        var result: [AudioDeviceInfo] = []
        for devID in deviceIDs {
            if !hasInputChannels(deviceID: devID) { continue }
            guard let uid = stringProperty(deviceID: devID, selector: kAudioDevicePropertyDeviceUID),
                  let name = stringProperty(deviceID: devID, selector: kAudioObjectPropertyName)
            else { continue }
            result.append(AudioDeviceInfo(id: devID, uid: uid, name: name))
        }
        return result
    }

    private static func defaultInputDeviceID() -> AudioDeviceID {
        var deviceID: AudioDeviceID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        return status == noErr ? deviceID : kAudioObjectUnknown
    }

    private static func resolveDeviceID(preferredUID: String) -> AudioDeviceID {
        if !preferredUID.isEmpty,
           let matched = listInputDevices().first(where: { $0.uid == preferredUID })
        {
            return matched.id
        }
        return defaultInputDeviceID()
    }

    private static func hasInputChannels(deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr, size > 0 else {
            return false
        }
        let rawPtr = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawPtr.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, rawPtr) == noErr else {
            return false
        }
        let bufferList = rawPtr.assumingMemoryBound(to: AudioBufferList.self)
        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) } > 0
    }

    private static func stringProperty(deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &cfStr) == noErr,
              let unwrapped = cfStr?.takeRetainedValue()
        else { return nil }
        return unwrapped as String
    }

    private static func streamFormat(deviceID: AudioDeviceID) -> AudioStreamBasicDescription? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &asbd) == noErr,
              asbd.mSampleRate > 0
        else { return nil }
        return asbd
    }

    private static func bufferFrameSize(deviceID: AudioDeviceID) -> UInt32? {
        var frames: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &frames) == noErr, frames > 0 else {
            return nil
        }
        return frames
    }

    @discardableResult
    private static func setBufferFrameSize(deviceID: AudioDeviceID, frames: UInt32) -> Bool {
        var value = frames
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        return AudioObjectSetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            UInt32(MemoryLayout<UInt32>.size),
            &value
        ) == noErr
    }

    /// Pre-binds the CoreAudio HAL IOProc for the target mic without starting capture (closed mic).
    func prepare(preferredDeviceUID: String) {
        audioQueue.async { [weak self] in
            guard let self, !self.isDeviceRunning else { return }
            _ = self.ensurePreparedOnAudioQueue(preferredUID: preferredDeviceUID)
        }
    }

    /// Starts capture asynchronously on the high-priority audio queue so the main thread and HUD never stall.
    func startAsync(preferredDeviceUID: String, onError: @escaping @Sendable (Error) -> Void) {
        let token: UInt64
        lock.lock()
        generation &+= 1
        token = generation
        pcmBuffer.removeAll(keepingCapacity: true)
        pcmBuffer.reserveCapacity(16_000 * 2 * 15)
        resamplePhase = 0.0
        lastSample = 0.0
        hasLastSample = false
        isRecording = true
        lock.unlock()

        audioQueue.async { [weak self] in
            guard let self else { return }

            // If cancelled before the audio queue ran (e.g. fast ⌥⌘I shortcut), skip opening hardware!
            self.lock.lock()
            let stillValid = (self.generation == token && self.isRecording)
            self.lock.unlock()
            guard stillValid else { return }

            do {
                try self.startHardwareOnAudioQueue(preferredUID: preferredDeviceUID)
            } catch {
                self.lock.lock()
                if self.generation == token {
                    self.isRecording = false
                }
                self.lock.unlock()
                onError(error)
            }
        }
    }

    /// Stops capture asynchronously on the audio queue (strictly ordered after any in-flight start)
    /// and delivers the captured 16 kHz mono PCM16 bytes.
    func stopAsync(completion: @escaping @Sendable (Data) -> Void) {
        lock.lock()
        generation &+= 1
        isRecording = false
        lock.unlock()

        audioQueue.async { [weak self] in
            guard let self else {
                completion(Data())
                return
            }
            self.stopHardwareOnAudioQueue()

            self.lock.lock()
            let captured = self.pcmBuffer
            self.pcmBuffer.removeAll(keepingCapacity: true)
            self.lock.unlock()

            completion(captured)
        }
    }

    func cancel() {
        stopAsync { _ in }
    }

    deinit {
        removeFormatListener()
        if preparedDeviceID != kAudioObjectUnknown, let proc = ioProcID {
            if isDeviceRunning {
                AudioDeviceStop(preparedDeviceID, proc)
            }
            AudioDeviceDestroyIOProcID(preparedDeviceID, proc)
            if let prev = previousBufferFrameSize {
                _ = Self.setBufferFrameSize(deviceID: preparedDeviceID, frames: prev)
            }
        }
    }

    // MARK: - Audio Queue Internals

    private static let halIOProc: AudioDeviceIOProc = { _, _, inInputData, _, _, _, clientData in
        guard let clientData else { return noErr }
        let recorder = Unmanaged<AudioRecorder>.fromOpaque(clientData).takeUnretainedValue()
        recorder.handleInputBuffers(inInputData)
        return noErr
    }

    private func teardownOnAudioQueue() {
        removeFormatListener()
        if preparedDeviceID != kAudioObjectUnknown, let proc = ioProcID {
            if isDeviceRunning {
                AudioDeviceStop(preparedDeviceID, proc)
                isDeviceRunning = false
            }
            AudioDeviceDestroyIOProcID(preparedDeviceID, proc)
            if let prev = previousBufferFrameSize {
                _ = Self.setBufferFrameSize(deviceID: preparedDeviceID, frames: prev)
            }
        }
        ioProcID = nil
        preparedDeviceID = kAudioObjectUnknown
        preparedDeviceUID = nil
        previousBufferFrameSize = nil
    }

    private func ensurePreparedOnAudioQueue(preferredUID: String) -> AudioDeviceID? {
        let targetID = Self.resolveDeviceID(preferredUID: preferredUID)
        guard targetID != kAudioObjectUnknown else { return nil }

        // Reuse existing IOProc if same device is already bound.
        if targetID == preparedDeviceID, ioProcID != nil, let asbd = Self.streamFormat(deviceID: targetID) {
            updateFormat(asbd)
            preparedDeviceUID = preferredUID
            return targetID
        }

        teardownOnAudioQueue()
        guard let asbd = Self.streamFormat(deviceID: targetID) else { return nil }
        updateFormat(asbd)

        // Lower input buffer from default 512 -> 128 frames (~2.67 ms at 48 kHz) to shave ~15-20 ms off first-sample onset.
        if let currentBuf = Self.bufferFrameSize(deviceID: targetID), currentBuf > 128 {
            if Self.setBufferFrameSize(deviceID: targetID, frames: 128) {
                previousBufferFrameSize = currentBuf
            }
        }

        var newProcID: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcID(
            targetID,
            Self.halIOProc,
            Unmanaged.passUnretained(self).toOpaque(),
            &newProcID
        )
        guard status == noErr, let boundProc = newProcID else {
            if let prev = previousBufferFrameSize {
                _ = Self.setBufferFrameSize(deviceID: targetID, frames: prev)
                previousBufferFrameSize = nil
            }
            return nil
        }

        preparedDeviceID = targetID
        preparedDeviceUID = preferredUID
        ioProcID = boundProc
        installFormatListener(deviceID: targetID)
        return targetID
    }

    /// Keeps `sampleRate`/channel layout current for the bound device so the zero-IPC hot path in
    /// `startHardwareOnAudioQueue` never resamples with a stale rate. Listener runs on `audioQueue`.
    private func installFormatListener(deviceID: AudioDeviceID) {
        removeFormatListener()
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, self.preparedDeviceID == deviceID,
                  let asbd = Self.streamFormat(deviceID: deviceID)
            else { return }
            self.updateFormat(asbd)
        }
        var installed = false
        for var address in Self.formatListenerAddresses {
            if AudioObjectAddPropertyListenerBlock(deviceID, &address, audioQueue, block) == noErr {
                installed = true
            }
        }
        if installed {
            formatListener = block
        }
    }

    private func removeFormatListener() {
        guard let block = formatListener, preparedDeviceID != kAudioObjectUnknown else {
            formatListener = nil
            return
        }
        for var address in Self.formatListenerAddresses {
            _ = AudioObjectRemovePropertyListenerBlock(preparedDeviceID, &address, audioQueue, block)
        }
        formatListener = nil
    }

    private func updateFormat(_ asbd: AudioStreamBasicDescription) {
        let floatFlag = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        lock.lock()
        sampleRate = asbd.mSampleRate
        channelsPerFrame = max(1, Int(asbd.mChannelsPerFrame))
        isFloat32 = floatFlag && asbd.mBitsPerChannel == 32
        bitsPerChannel = asbd.mBitsPerChannel
        lock.unlock()
    }

    private func startHardwareOnAudioQueue(preferredUID: String) throws {
        // Hot path: if the target mic is already bound (kept fresh by CoreAudio device & default-input
        // listeners), skip device enumeration and stream-format IPC and jump straight to AudioDeviceStart.
        let devID: AudioDeviceID
        let proc: AudioDeviceIOProcID
        if preparedDeviceUID == preferredUID,
           preparedDeviceID != kAudioObjectUnknown,
           let boundProc = ioProcID
        {
            devID = preparedDeviceID
            proc = boundProc
        } else {
            guard let prepared = ensurePreparedOnAudioQueue(preferredUID: preferredUID),
                  let boundProc = ioProcID
            else {
                throw NSError(domain: "PonderAudio", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "No active audio input device found."
                ])
            }
            devID = prepared
            proc = boundProc
        }

        var status = AudioDeviceStart(devID, proc)
        if status != noErr {
            // Hardware route or rate may have changed; rebind once and retry.
            teardownOnAudioQueue()
            guard let retryID = ensurePreparedOnAudioQueue(preferredUID: preferredUID),
                  let retryProc = ioProcID
            else {
                throw NSError(domain: "PonderAudio", code: Int(status), userInfo: [
                    NSLocalizedDescriptionKey: "Could not start audio input (OSStatus \(status))."
                ])
            }
            status = AudioDeviceStart(retryID, retryProc)
            guard status == noErr else {
                throw NSError(domain: "PonderAudio", code: Int(status), userInfo: [
                    NSLocalizedDescriptionKey: "Could not start audio input (OSStatus \(status))."
                ])
            }
        }
        isDeviceRunning = true
    }

    private func stopHardwareOnAudioQueue() {
        guard isDeviceRunning, preparedDeviceID != kAudioObjectUnknown, let proc = ioProcID else { return }
        AudioDeviceStop(preparedDeviceID, proc)
        isDeviceRunning = false
    }

    // MARK: - Realtime Input Resampling (Any Rate/Channels -> 16 kHz Mono PCM16)

    private func handleInputBuffers(_ inputListPtr: UnsafePointer<AudioBufferList>) {
        lock.lock()
        guard isRecording else {
            lock.unlock()
            return
        }
        let inRate = sampleRate
        let floatMode = isFloat32
        let bits = bitsPerChannel
        lock.unlock()

        let sampleBytes: Int
        let intScale: Float
        if floatMode {
            sampleBytes = 4
            intScale = 1.0
        } else if bits == 32 {
            sampleBytes = 4
            intScale = 1.0 / 2_147_483_648.0
        } else if bits == 16 {
            sampleBytes = 2
            intScale = 1.0 / 32768.0
        } else {
            return
        }

        // Each AudioBuffer is one device stream carrying `mNumberChannels` interleaved channels
        // (1 for non-interleaved layouts). Downmix every channel of every stream to mono.
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputListPtr))
        var frameCount = Int.max
        for buf in buffers where buf.mData != nil {
            let ch = max(1, Int(buf.mNumberChannels))
            frameCount = min(frameCount, Int(buf.mDataByteSize) / (sampleBytes * ch))
        }
        guard frameCount != Int.max, frameCount > 0 else { return }

        var mono = [Float](repeating: 0, count: frameCount)
        var totalChannels = 0
        for buf in buffers {
            guard let raw = buf.mData else { continue }
            let ch = max(1, Int(buf.mNumberChannels))
            totalChannels += ch
            if floatMode {
                let ptr = raw.assumingMemoryBound(to: Float.self)
                if ch == 1 {
                    for f in 0..<frameCount { mono[f] += ptr[f] }
                } else {
                    for f in 0..<frameCount {
                        let base = f * ch
                        for c in 0..<ch { mono[f] += ptr[base + c] }
                    }
                }
            } else if bits == 32 {
                let ptr = raw.assumingMemoryBound(to: Int32.self)
                for f in 0..<frameCount {
                    let base = f * ch
                    for c in 0..<ch { mono[f] += Float(ptr[base + c]) }
                }
            } else {
                let ptr = raw.assumingMemoryBound(to: Int16.self)
                for f in 0..<frameCount {
                    let base = f * ch
                    for c in 0..<ch { mono[f] += Float(ptr[base + c]) }
                }
            }
        }
        guard totalChannels > 0 else { return }
        let gain = intScale / Float(totalChannels)
        if gain != 1.0 {
            for f in 0..<frameCount { mono[f] *= gain }
        }

        guard !mono.isEmpty else { return }

        // Compute normalized RMS voice level for the live HUD waveform (~25-30 Hz).
        var sumSq: Float = 0
        for s in mono { sumSq += s * s }
        let rms = sqrt(sumSq / Float(mono.count))
        let level = min(1.0, max(0.0, pow(rms * 5.5, 0.72)))

        // Phase-continuous linear resampling from `inRate` -> 16,000 Hz Int16.
        let step = inRate / 16_000.0
        var emitLevel = false

        lock.lock()
        if isRecording {
            var pos = resamplePhase
            let count = mono.count
            let prev = hasLastSample ? lastSample : mono[0]

            while pos < Double(count) {
                let sample: Float
                if pos < 0 {
                    let frac = Float(pos + 1.0)
                    sample = prev + (mono[0] - prev) * frac
                } else {
                    let idx = Int(pos)
                    let frac = Float(pos - Double(idx))
                    let s0 = mono[idx]
                    let s1 = (idx + 1 < count) ? mono[idx + 1] : s0
                    sample = s0 + (s1 - s0) * frac
                }
                let clamped = max(-1.0, min(1.0, sample))
                var i16 = Int16(clamped * 32767.0).littleEndian
                withUnsafeBytes(of: &i16) { pcmBuffer.append(contentsOf: $0) }
                pos += step
            }

            resamplePhase = pos - Double(count)
            lastSample = mono[count - 1]
            hasLastSample = true

            let now = CFAbsoluteTimeGetCurrent()
            if now - lastLevelEmit >= 0.033 {
                lastLevelEmit = now
                emitLevel = true
            }
        }
        lock.unlock()

        if emitLevel, let cb = onLevel {
            cb(level)
        }
    }
}
