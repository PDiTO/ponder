import AudioToolbox
import CoreAudio
import Foundation
import os

/// Ultra-low-latency chime engine backed directly by CoreAudio `DefaultOutput` AudioUnit.
/// - Cold start (speakers asleep): ~29 ms to first audio (vs ~164 ms with AVAudioPlayer).
/// - Warm standby (active dictation / stop chime / follow-up within 8 s): ~1-3 ms.
/// - Idle after 8 s: output unit stops cleanly (0% CPU, never blocks sleep or Bluetooth).
/// - Output-only: never triggers the macOS orange microphone indicator.
final class SoundFeedback: @unchecked Sendable {
    private enum Cue {
        case start
        case stop
        case error
    }

    private final class RenderState: @unchecked Sendable {
        struct Playback {
            var currentCue: Cue?
            var frameIndex: Int = 0
        }

        let startSamples: [Float]
        let stopSamples: [Float]
        let errorSamples: [Float]

        private let playback = OSAllocatedUnfairLock(initialState: Playback())

        init() {
            startSamples = Self.makeTone(freqStart: 660, freqEnd: 880, durationMs: 28, amplitude: 0.16)
            stopSamples = Self.makeTone(freqStart: 560, freqEnd: 410, durationMs: 24, amplitude: 0.14)
            errorSamples = Self.makeTone(freqStart: 280, freqEnd: 220, durationMs: 55, amplitude: 0.18)
        }

        func trigger(_ cue: Cue) {
            playback.withLock { state in
                state.currentCue = cue
                state.frameIndex = 0
            }
        }

        func clear() {
            playback.withLock { state in
                state.currentCue = nil
                state.frameIndex = 0
            }
        }

        func render(into bufferList: UnsafeMutablePointer<AudioBufferList>, frameCount: Int) {
            let (samples, startIndex): ([Float]?, Int) = playback.withLock { state in
                let start = state.frameIndex
                let buf: [Float]?
                switch state.currentCue {
                case .start: buf = startSamples
                case .stop: buf = stopSamples
                case .error: buf = errorSamples
                case nil: buf = nil
                }
                if let buf {
                    let next = start + frameCount
                    if next >= buf.count {
                        state.currentCue = nil
                        state.frameIndex = 0
                    } else {
                        state.frameIndex = next
                    }
                }
                return (buf, start)
            }

            let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
            guard let samples else {
                for buf in buffers {
                    if let ptr = buf.mData {
                        memset(ptr, 0, Int(buf.mDataByteSize))
                    }
                }
                return
            }

            let total = samples.count
            for buf in buffers {
                guard let ptr = buf.mData?.assumingMemoryBound(to: Float.self) else { continue }
                let count = min(frameCount, Int(buf.mDataByteSize) / MemoryLayout<Float>.size)
                for f in 0..<count {
                    let idx = startIndex + f
                    ptr[f] = idx < total ? samples[idx] : 0.0
                }
            }
        }

        private static func makeTone(
            freqStart: Double,
            freqEnd: Double,
            durationMs: Int,
            amplitude: Float
        ) -> [Float] {
            let sampleRate = 48_000.0
            let count = Int(sampleRate * Double(durationMs) / 1000.0)
            var out = [Float](repeating: 0, count: count)
            var phase = 0.0
            for i in 0..<count {
                let t = Double(i) / Double(max(count - 1, 1))
                let freq = freqStart + (freqEnd - freqStart) * t
                phase += 2.0 * .pi * freq / sampleRate
                let env = sin(.pi * t)
                out[i] = Float(sin(phase) * env) * amplitude
            }
            return out
        }
    }

    private let queue = DispatchQueue(label: "dev.pdito.ponder.sound", qos: .userInteractive)
    private let state = RenderState()
    private var audioUnit: AudioComponentInstance?
    private var isUnitRunning = false
    private var standbyStopWorkItem: DispatchWorkItem?
    private let standbySeconds: TimeInterval = 8.0

    init() {
        queue.async { [weak self] in
            self?.setupAudioUnitOnQueue()
        }
    }

    deinit {
        standbyStopWorkItem?.cancel()
        teardownAudioUnitSync()
    }

    func playStart() {
        play(.start)
    }

    func playStop() {
        play(.stop)
    }

    func playError() {
        play(.error)
    }

    func shutdown() {
        state.clear()
        queue.sync {
            standbyStopWorkItem?.cancel()
            standbyStopWorkItem = nil
            teardownAudioUnitSync()
        }
    }

    private func play(_ cue: Cue) {
        // Arm the render buffer immediately so an already-warm output unit emits audio on
        // the very next 2.67 ms hardware render callback without waiting for queue dispatch.
        state.trigger(cue)
        queue.async { [weak self] in
            self?.ensureRunningAndExtendStandbyOnQueue()
        }
    }

    private func ensureRunningAndExtendStandbyOnQueue() {
        if audioUnit == nil {
            setupAudioUnitOnQueue()
        }
        guard let unit = audioUnit else { return }

        if !isUnitRunning {
            var status = AudioOutputUnitStart(unit)
            if status != noErr {
                // Output route or system wake may have invalidated the unit; recreate once.
                teardownAudioUnitSync()
                setupAudioUnitOnQueue()
                if let recreated = audioUnit {
                    status = AudioOutputUnitStart(recreated)
                }
            }
            isUnitRunning = (status == noErr)
        }

        standbyStopWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.isUnitRunning, let unit = self.audioUnit else { return }
            AudioOutputUnitStop(unit)
            self.isUnitRunning = false
        }
        standbyStopWorkItem = workItem
        queue.asyncAfter(deadline: .now() + standbySeconds, execute: workItem)
    }

    private func setupAudioUnitOnQueue() {
        guard audioUnit == nil else { return }

        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_DefaultOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let comp = AudioComponentFindNext(nil, &desc) else { return }

        var unit: AudioComponentInstance?
        guard AudioComponentInstanceNew(comp, &unit) == noErr, let unit else { return }

        // Request 128-frame per-client buffer (~2.67 ms at 48 kHz) for crisp chime onset.
        var bufferFrames: UInt32 = 128
        _ = AudioUnitSetProperty(
            unit,
            kAudioDevicePropertyBufferFrameSize,
            kAudioUnitScope_Global,
            0,
            &bufferFrames,
            UInt32(MemoryLayout<UInt32>.size)
        )

        var streamDesc = AudioStreamBasicDescription(
            mSampleRate: 48_000.0,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let formatStatus = AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Input,
            0,
            &streamDesc,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        )
        guard formatStatus == noErr else {
            AudioComponentInstanceDispose(unit)
            return
        }

        let callback: AURenderCallback = { refCon, _, _, _, inNumberFrames, ioData in
            guard let ioData else { return noErr }
            let renderState = Unmanaged<RenderState>.fromOpaque(refCon).takeUnretainedValue()
            renderState.render(into: ioData, frameCount: Int(inNumberFrames))
            return noErr
        }
        var cbStruct = AURenderCallbackStruct(
            inputProc: callback,
            inputProcRefCon: Unmanaged.passUnretained(state).toOpaque()
        )
        let cbStatus = AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_SetRenderCallback,
            kAudioUnitScope_Input,
            0,
            &cbStruct,
            UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        )
        guard cbStatus == noErr, AudioUnitInitialize(unit) == noErr else {
            AudioComponentInstanceDispose(unit)
            return
        }

        audioUnit = unit
    }

    private func teardownAudioUnitSync() {
        guard let unit = audioUnit else { return }
        if isUnitRunning {
            AudioOutputUnitStop(unit)
            isUnitRunning = false
        }
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        audioUnit = nil
    }
}
