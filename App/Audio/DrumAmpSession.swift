import AVFoundation
import Combine
import CoreAudio
import Foundation

@MainActor
final class DrumAmpSession: ObservableObject {
    struct Levels: Equatable {
        var input: Float = 0
        var output: Float = 0
        var clipping = false
    }

    @Published private(set) var input: AudioDevice?
    @Published private(set) var output: AudioDevice?
    @Published private(set) var inputChannelCount = 0
    @Published private(set) var monitoring = false
    @Published private(set) var starting = false
    @Published private(set) var message: String?
    @Published private(set) var levels = Levels()
    @Published var channels: DrumAmpChannels = .mono1
    @Published var tone = DrumAmpTone() { didSet { audio?.setTone(tone) } }

    private weak var bass: AmpSession?
    private var audio: DrumAmpAudio?
    private var hardwareListener: AudioObjectPropertyListenerBlock?
    private var engineListener: NSObjectProtocol?
    private var meterTask: Task<Void, Never>?
    private var startAttempt = 0
    private var inputClipTime: TimeInterval = 0
    private var monitorBuffers: [MonitorBuffer] = []

    private struct MonitorBuffer {
        let device: AudioDeviceID
        let original: UInt32
        let applied: UInt32
    }

    var hasLineInput: Bool { input != nil && input?.isLaptopMic == false && inputChannelCount > 0 }

    func open(bass: AmpSession) {
        guard hardwareListener == nil else { return }
        self.bass = bass
        refreshRoute()
        hardwareListener = CoreAudioDevices.addHardwareListener { [weak self] in self?.refreshRoute() }
    }

    func close() {
        stop()
        if let hardwareListener { CoreAudioDevices.removeHardwareListener(hardwareListener) }
        hardwareListener = nil
        bass = nil
        message = nil
    }

    func toggle() async {
        if monitoring {
            stop()
            return
        }
        guard !starting, let bass else { return }
        refreshRoute()
        guard hasLineInput else {
            message = "Select your audio interface as the Mac's sound input."
            return
        }
        guard output != nil else {
            message = "Select headphones or speakers as the Mac's sound output."
            return
        }

        startAttempt += 1
        let attempt = startAttempt
        starting = true
        message = nil
        defer { if startAttempt == attempt { starting = false } }

        let permission = await Self.requestAudioInput()
        guard startAttempt == attempt, !Task.isCancelled else { return }
        guard permission else {
            message = "Allow audio input for xzyqrn amp in System Settings → Privacy & Security → Microphone."
            return
        }

        do {
            let matrix = try await DrumAmpAudio.makeMatrix()
            guard startAttempt == attempt, !Task.isCancelled else { return }
            try bass.stopForDrumAmp()
            refreshRoute()
            guard hasLineInput, let input else { throw DrumAmpAudio.Failure.noInput }
            guard let output else { throw DrumAmpAudio.Failure.noOutput }

            monitorBuffers = Self.lowerMonitorBuffers(input: input, output: output)
            let next: DrumAmpAudio
            do {
                next = try startAudio(matrix: matrix, recorder: bass.recorder)
            } catch where !monitorBuffers.isEmpty {
                restoreMonitorBuffers()
                let fallbackMatrix = try await DrumAmpAudio.makeMatrix()
                guard startAttempt == attempt, !Task.isCancelled else { return }
                next = try startAudio(matrix: fallbackMatrix, recorder: bass.recorder)
            }
            audio = next
            monitoring = true
            bass.drumMonitoringStarted(sampleRate: next.engine.mainMixerNode.outputFormat(forBus: 0).sampleRate)
            let engineID = ObjectIdentifier(next.engine)
            engineListener = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: next.engine, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self, let engine = self.audio?.engine,
                          ObjectIdentifier(engine) == engineID, !engine.isRunning else { return }
                    self.stopForRouteChange()
                }
            }
            startMetering()
        } catch {
            if startAttempt == attempt {
                restoreMonitorBuffers()
                message = error.localizedDescription
            }
        }
    }

    private func startAudio(matrix: AVAudioUnit, recorder: Recorder) throws -> DrumAmpAudio {
        let next = DrumAmpAudio(matrix: matrix)
        try next.start(channels: channels, tone: tone, recorder: recorder)
        return next
    }

    func stop() {
        startAttempt += 1
        starting = false
        meterTask?.cancel()
        meterTask = nil
        if let engineListener { NotificationCenter.default.removeObserver(engineListener) }
        engineListener = nil
        audio?.engine.stop()
        audio = nil
        if monitoring { bass?.drumMonitoringStopped() }
        monitoring = false
        restoreMonitorBuffers()
        levels = Levels()
        inputClipTime = 0
    }

    private static func requestAudioInput() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    private func refreshRoute() {
        let defaults = (input: CoreAudioDevices.defaultInputID(), output: CoreAudioDevices.defaultOutputID())
        let route = bass?.physicalAudioRoute(defaults) ?? defaults
        let devices = CoreAudioDevices.list()
        let nextInput = devices.first { $0.id == route.input && $0.hasInput }
        let nextOutput = devices.first { $0.id == route.output && $0.hasOutput }
        let nextCount = nextInput.map { CoreAudioDevices.inputChannelCount(device: $0.id) } ?? 0
        if monitoring, input?.id != nextInput?.id || output?.id != nextOutput?.id || inputChannelCount != nextCount {
            stopForRouteChange()
        }
        if input != nextInput { input = nextInput }
        if output != nextOutput { output = nextOutput }
        if inputChannelCount != nextCount { inputChannelCount = nextCount }
        if channels.requiredInputs > nextCount { channels = .mono1 }
    }

    private func stopForRouteChange() {
        stop()
        message = "The sound device changed. Check the input and output, then start monitoring again."
    }

    private static func lowerMonitorBuffers(input: AudioDevice, output: AudioDevice) -> [MonitorBuffer] {
        guard !input.isWireless, !output.isWireless else { return [] }
        let devices = input.id == output.id ? [input.id] : [input.id, output.id]
        let originals = devices.map { ($0, CoreAudioDevices.currentBufferFrameSize(device: $0)) }
        for (device, size) in originals where size > 128 && CoreAudioDevices.clampBuffer(128, device: device) < size {
            CoreAudioDevices.setBufferFrameSize(128, device: device)
        }
        return originals.compactMap { device, original in
            let applied = CoreAudioDevices.currentBufferFrameSize(device: device)
            guard original > 0, applied > 0, applied != original else { return nil }
            return MonitorBuffer(device: device, original: original, applied: applied)
        }
    }

    private func restoreMonitorBuffers() {
        for buffer in monitorBuffers where CoreAudioDevices.currentBufferFrameSize(device: buffer.device) == buffer.applied {
            CoreAudioDevices.setBufferFrameSize(buffer.original, device: buffer.device)
        }
        monitorBuffers.removeAll()
    }

    private func startMetering() {
        meterTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                guard let self, let audio = self.audio else { return }
                self.bass?.refreshRecordingMetrics()
                let peaks = audio.takePeaks()
                let now = ProcessInfo.processInfo.systemUptime
                if peaks.input >= 0.995 { self.inputClipTime = now + 1 }
                let next = Levels(
                    input: max(peaks.input, self.levels.input * 0.78),
                    output: max(peaks.output, self.levels.output * 0.78),
                    clipping: self.inputClipTime > now
                )
                if next != self.levels { self.levels = next }
            }
        }
    }
}
