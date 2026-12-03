import Accelerate
import AudioToolbox
import AVFoundation
import os

enum DrumAmpChannels: String, CaseIterable, Identifiable {
    case mono1 = "Mono · Input 1"
    case mono2 = "Mono · Input 2"
    case stereo = "Stereo · Inputs 1–2"

    var id: Self { self }
    var requiredInputs: Int { self == .mono1 ? 1 : 2 }

    func input(forOutput output: UInt32) -> UInt32 {
        switch self {
        case .mono1: return 0
        case .mono2: return 1
        case .stereo: return output
        }
    }
}

struct DrumAmpTone: Equatable {
    var inputGain = 0.0
    var low = 0.0
    var mid = 0.0
    var high = 0.0
    var master = -6.0
}

final class DrumAmpAudio {
    enum Failure: LocalizedError {
        case bassRecording
        case bassStarting
        case noInput
        case noOutput
        case unavailableChannels
        case routing(OSStatus)

        var errorDescription: String? {
            switch self {
            case .bassRecording: return "Finish the bass recording before starting Drum Amp."
            case .bassStarting: return "Wait for Bass Amp to finish connecting, then start Drum Amp."
            case .noInput: return "The selected input has no audio stream. Check your interface in macOS Sound settings."
            case .noOutput: return "The selected output has no audio stream. Choose another output in macOS Sound settings."
            case .unavailableChannels: return "This input doesn't have the channels selected in Drum Amp."
            case .routing(let code): return "Couldn't configure the drum input channels (Core Audio \(code))."
            }
        }
    }

    let engine = AVAudioEngine()
    private let matrix: AVAudioUnit
    private let eq = AVAudioUnitEQ(numberOfBands: 3)
    private let limiter = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: kAudioUnitSubType_PeakLimiter,
        componentManufacturer: kAudioUnitManufacturer_Apple,
        componentFlags: 0,
        componentFlagsMask: 0
    ))
    private let inputMeter = DrumAmpPeakMeter()
    private let outputMeter = DrumAmpPeakMeter()

    static func makeMatrix() async throws -> AVAudioUnit {
        try await AVAudioUnit.instantiate(with: AudioComponentDescription(
            componentType: kAudioUnitType_Mixer,
            componentSubType: kAudioUnitSubType_MatrixMixer,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        ))
    }

    init(matrix: AVAudioUnit) {
        self.matrix = matrix
        let bands = eq.bands
        bands[0].filterType = .lowShelf
        bands[0].frequency = 100
        bands[1].filterType = .parametric
        bands[1].frequency = 850
        bands[1].bandwidth = 1.5
        bands[2].filterType = .highShelf
        bands[2].frequency = 5_500
        for band in bands { band.bypass = false }
    }

    func start(channels: DrumAmpChannels, tone: DrumAmpTone, recorder: Recorder) throws {
        let output = engine.outputNode.outputFormat(forBus: 0)
        guard output.channelCount > 0, output.sampleRate > 0 else { throw Failure.noOutput }

        let input = engine.inputNode
        let hardware = input.inputFormat(forBus: 0)
        let format = input.outputFormat(forBus: 0)
        guard hardware.channelCount > 0, hardware.sampleRate > 0,
              format.channelCount > 0, format.sampleRate > 0 else { throw Failure.noInput }

        try connect(input: input, format: format, channels: channels, tone: tone)
        matrix.installTap(onBus: 0, bufferSize: 512, format: nil) { [inputMeter] buffer, _ in
            inputMeter.accumulate(buffer)
        }
        let recordingFeed = DrumRecordingFeed(recorder: recorder)
        engine.mainMixerNode.installTap(onBus: 0, bufferSize: 512, format: nil) { [outputMeter, recordingFeed] buffer, _ in
            outputMeter.accumulate(buffer)
            recordingFeed.push(buffer)
        }
        try engine.start()
    }

    // The channel matrix handles interface layouts before EQ and sample-rate conversion.
    func connect(input: AVAudioNode, format: AVAudioFormat, channels: DrumAmpChannels, tone: DrumAmpTone) throws {
        guard format.channelCount >= channels.requiredInputs,
              let stereo = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: 2) else {
            throw Failure.unavailableChannels
        }
        for node in [matrix, eq, limiter] { engine.attach(node) }
        engine.connect(input, to: matrix, format: format)
        engine.connect(matrix, to: eq, format: stereo)
        engine.connect(eq, to: limiter, format: stereo)
        engine.connect(limiter, to: engine.mainMixerNode, format: stereo)
        setTone(tone)
        engine.prepare()

        let unit = matrix.audioUnit
        func set(_ scope: AudioUnitScope, _ element: AudioUnitElement, _ value: Float) throws {
            let status = AudioUnitSetParameter(unit, kMatrixMixerParam_Volume, scope, element, value, 0)
            guard status == noErr else { throw Failure.routing(status) }
        }
        try set(kAudioUnitScope_Global, UInt32.max, 1)
        for channel in 0..<format.channelCount {
            try set(kAudioUnitScope_Input, channel, channel < 2 ? 1 : 0)
        }
        for output: UInt32 in [0, 1] {
            try set(kAudioUnitScope_Output, output, 1)
            for input in 0..<min(2, format.channelCount) {
                let crosspoint = (input << 16) | output
                try set(kAudioUnitScope_Global, crosspoint, input == channels.input(forOutput: output) ? 1 : 0)
            }
        }
    }

    func setTone(_ tone: DrumAmpTone) {
        eq.globalGain = Float(tone.inputGain)
        eq.bands[0].gain = Float(tone.low)
        eq.bands[1].gain = Float(tone.mid)
        eq.bands[2].gain = Float(tone.high)
        engine.mainMixerNode.outputVolume = Float(pow(10, tone.master / 20))
    }

    func takePeaks() -> (input: Float, output: Float) {
        (inputMeter.take(), outputMeter.take())
    }
}

/// The shared take writer accepts mono PCM. The headphone monitor stays stereo.
final class DrumRecordingFeed: @unchecked Sendable {
    private static let capacity = 32_768
    private let recorder: Recorder
    private let mix = UnsafeMutablePointer<Float>.allocate(capacity: capacity)

    init(recorder: Recorder) { self.recorder = recorder }

    deinit { mix.deallocate() }

    func push(_ buffer: AVAudioPCMBuffer) {
        guard recorder.armed, let channels = buffer.floatChannelData else { return }
        let frames = Int(buffer.frameLength)
        guard frames > 0, frames <= Self.capacity else { return }
        let channelCount = buffer.format.channelCount
        if channelCount == 1 {
            recorder.push(channels[0], frames: frames)
            return
        }
        let stride = buffer.format.isInterleaved ? vDSP_Stride(channelCount) : 1
        vDSP_vadd(channels[0], stride, channels[1], stride, mix, 1, vDSP_Length(frames))
        var half: Float = 0.5
        vDSP_vsmul(mix, 1, &half, mix, 1, vDSP_Length(frames))
        recorder.push(mix, frames: frames)
    }
}

private final class DrumAmpPeakMeter: @unchecked Sendable {
    private let peak = OSAllocatedUnfairLock(initialState: Float.zero)

    func accumulate(_ buffer: AVAudioPCMBuffer) {
        guard let samples = buffer.floatChannelData, buffer.frameLength > 0 else { return }
        var maximum: Float = 0
        let stride = buffer.format.isInterleaved ? vDSP_Stride(buffer.format.channelCount) : 1
        for channel in 0..<Int(buffer.format.channelCount) {
            var value: Float = 0
            vDSP_maxmgv(samples[channel], stride, &value, vDSP_Length(buffer.frameLength))
            maximum = max(maximum, value)
        }
        // A meter update can be dropped if the UI is reading it. Never wait on the audio callback.
        let measured = maximum
        _ = peak.withLockIfAvailable { $0 = max($0, measured) }
    }

    func take() -> Float {
        peak.withLock { value in
            let maximum = value
            value = 0
            return maximum
        }
    }
}
