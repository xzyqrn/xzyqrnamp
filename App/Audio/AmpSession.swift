import AppKit
import AVFoundation
import Combine
import CoreAudio
import Foundation
import Observation
import SwiftUI
import UniformTypeIdentifiers

private final class TakePlaybackDelegate: NSObject, AVAudioPlayerDelegate {
    var onFinish: (() -> Void)?

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        onFinish?()
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        onFinish?()
    }
}

/// Observe these readings in the views that display them, independently of rig controls.
@MainActor @Observable
final class AmpLiveMetrics {
    struct Levels: Equatable {
        var inputPeak: Double = 0
        var outputPeak: Double = 0
        var inputClip = false
        var outputClip = false
    }

    struct Pitch: Equatable {
        var hz: Double = 0
        var confidence: Double = 0
    }

    struct Recording: Equatable {
        var elapsed: TimeInterval = 0
        var peak: Double = 0
    }

    struct Diagnostics: Equatable {
        var inputRmsDb: Double = -120
        var inputPeakDb: Double = -120
        var noiseFloorDb: Double = -120
        var clipping = false
        var clockCondition = "Unknown"
        var message = "Power on, then stop playing for a moment to measure the input."
    }

    fileprivate(set) var levels = Levels()
    fileprivate(set) var pitch = Pitch()
    fileprivate(set) var recording = Recording()
    fileprivate(set) var diagnostics = Diagnostics()
}

@MainActor
final class AmpSession: ObservableObject {
    enum AmpMode {
        case bass, drums
    }

    @Published private(set) var ampMode: AmpMode = .bass
    @Published var isRunning = false
    @Published private(set) var isDrumMonitoring = false
    @Published var status = "Off"
    @Published var errorMessage: String?
    @Published var devices: [AudioDevice] = []
    @Published var inputDeviceID: AudioDeviceID = CoreAudioDevices.defaultInputID()
    @Published var outputDeviceID: AudioDeviceID = CoreAudioDevices.defaultOutputID()
    @Published var bufferSize: UInt32 = 128
    /// 0 Channel 1, 1 Channel 2, 2 Sum 1+2, 3 Auto (stronger channel, never sums).
    @Published var inputChannel: Int = 0
    /// 0 means follow whatever the jack / interface is already using.
    @Published var sampleRate: Double = 0
    @Published var hardwareSampleRate: Double = 48000
    @Published var hardwareBuffer: UInt32 = 256
    @Published var latencyMs: Double = 0
    @Published var latencyIsEstimated = true

    @Published var inputGainDb: Double = 0
    @Published var outputGainDb: Double = -3
    @Published var gateThresholdDb: Double = -40
    @Published var bassDb: Double = 0
    @Published var midDb: Double = 0
    @Published var trebleDb: Double = 0
    @Published var midFreqIndex: Int = 1 // 0: 220Hz, 1: 450Hz, 2: 800Hz, 3: 1.6kHz, 4: 3.0kHz
    @Published var ultraLoOn = false
    @Published var ultraHiOn = false
    @Published var selectedCabinet = "bass-4x10.wav"
    @Published var gateOn = false
    @Published var expanderOn = true
    @Published var nrOn = false
    @Published var namOn = false
    @Published var cleanAmpOn = false
    @Published var irOn = false
    @Published var eqOn = false
    @Published var bypass = false
    @Published var tunerMute = false

    static let availableCabinets: [(id: String, name: String)] = [
        ("bass-8x10.wav", "Ampeg SVT 8x10"),
        ("bass-4x10.wav", "Darkglass 4x10"),
        ("bass-2x12.wav", "Mesa Boogie 2x12"),
        ("bass-1x15.wav", "Aguilar DB 1x15"),
    ]

    @Published var compOn = false
    @Published var compThresholdDb: Double = -24
    @Published var compRatio: Double = 4
    @Published var compMakeupDb: Double = 2

    @Published var driveOn = false
    @Published var driveAmount: Double = 0.35
    @Published var driveTone: Double = 0.5
    @Published var driveMix: Double = 0.55

    @Published var octaverOn = false
    @Published var octaverMix: Double = 0.35
    @Published var octaverTone: Double = 0.45

    @Published var envelopeOn = false
    @Published var envelopeSensitivity: Double = 0.55
    @Published var envelopeResonance: Double = 0.45
    @Published var envelopeMix: Double = 0.65

    @Published var utilityFilterOn = true
    @Published var highPassHz: Double = 25
    @Published var lowPassHz: Double = 16000

    @Published var chorusOn = false
    @Published var chorusRate: Double = 0.8
    @Published var chorusDepth: Double = 0.4
    @Published var chorusMix: Double = 0.35

    @Published var delayOn = false
    @Published var delayTimeMs: Double = 180
    @Published var delayFeedback: Double = 0.28
    @Published var delayMix: Double = 0.22

    @Published var reverbOn = false
    @Published var reverbSize: Double = 0.4
    @Published var reverbDamp: Double = 0.45
    @Published var reverbMix: Double = 0.2

    @Published var namName = "Passthrough"
    @Published var irName = "No cabinet"
    @Published var namPath: URL?
    @Published var irPath: URL?

    let liveMetrics = AmpLiveMetrics()

    @Published var presets: [AmpPreset] = AmpPreset.bundled
    @Published var selectedPresetID: String = AmpPreset.bundled.first?.id ?? "practice"

    @Published var beatStyle: BeatStyle = .rock
    @Published var beatBPM: Double = 100
    @Published var beatOn = false
    @Published var beatVolume: Double = 0.5
    @Published var countInBars: Int = 1
    @Published var practiceAutoIncrease = false
    @Published var practiceIncreaseStep: Double = 5
    private var lastTempoTap: TimeInterval?

    @Published var isRecording = false
    @Published var recordBassOnly = false
    @Published var recordMode: RecordMode = .audio
    @Published private(set) var cameras: [CameraInfo] = []
    @Published private(set) var selectedCameraIDs: [String] = []
    @Published private(set) var isSharingScreen = false
    @Published private(set) var videoLayers: [VideoLayer] = []
    @Published private(set) var videoSourceMessage: String?
    @Published var isFinishingRecording = false
    @Published var takes: [RecordingTake] = []
    @Published var playingTakeID: String?

    private var preferredCameraIDs: [String]?
    private var cameraRevision = 0
    private var videoFrames: [VideoSourceID: CGRect] = [:]

    let beatPlayer = BeatPlayer()
    let recorder = Recorder()
    let videoRecorder = VideoRecorder()
    private lazy var screenCapture = VideoScreenCapture(
        recorder: videoRecorder,
        onChange: { [weak self] sharing in
            guard let self else { return }
            self.isSharingScreen = sharing
            self.updateVideoLayout()
        },
        onError: { [weak self] message in self?.errorMessage = message }
    )
    private var cameraObserver: NSKeyValueObservation?
    private let outputTap = SystemOutputTap()
    private var takePlayer: AVAudioPlayer?
    private var takePlaybackDelegate: TakePlaybackDelegate?
    private let videoTakePanel = VideoTakePanelController()
    private var pendingVideoURL: URL?
    private var pendingAudioURL: URL?
    private var audioIsTemporary = false
    private var recordOp: Task<Void, Never>?
    private var stopAfterStart = false

    private var engine = AVAudioEngine()
    private var sinkNode: AVAudioSinkNode?
    private var sourceNode: AVAudioSourceNode?
    private var renderState: AudioRenderState?
    private var analogAggregateID: AudioDeviceID = 0
    private var analogDuplexRoute = false
    private var baseMonitoringFrames = 0
    private var lastFIFOUnderflowFrames: UInt64 = 0
    private var lastFIFOOverflowFrames: UInt64 = 0
    private var meterTimer: Timer?
    private var hardwareListener: AudioObjectPropertyListenerBlock?
    private var configurationObserver: NSObjectProtocol?
    private var reconnectTask: Task<Void, Never>?
    private var currentNAMBookmark: Data?
    private var currentIRBookmark: Data?
    private var isStarting = false
    private let processor = AmpProcessorShared()!

    static let cleanAmpName = "xzyqrn Vintage Clean"
    static let passthroughAmpName = "Passthrough"
    private static let lastNAMBookmarkKey = "xzyqrn.lastNAMBookmark"
    private static let lastIRBookmarkKey = "xzyqrn.lastIRBookmark"
    private static let recordModeKey = "xzyqrn.recordMode"
    private static let cameraIDKey = "xzyqrn.cameraID"
    private static let cameraIDsKey = "xzyqrn.cameraIDs"

    var inputLabel: String {
        devices.first(where: { $0.id == inputDeviceID })?.displayName ?? "System input"
    }

    var outputLabel: String {
        devices.first(where: { $0.id == outputDeviceID })?.displayName ?? "System output"
    }

    var jackHint: String? {
        if let device = devices.first(where: {
            ($0.id == inputDeviceID || $0.id == outputDeviceID) && $0.isWireless
        }) {
            return "\(device.name) adds wireless monitoring delay. For live playing, use a wired audio interface and headphones."
        }
        let analogIn = devices.first(where: \.isAnalogInput)
        let analogOut = devices.first(where: \.isAnalogOutput)
        if analogIn == nil {
            if analogOut != nil {
                return "Output-only adapter detected. A stereo 3.5 mm-to-two-instrument-plug cable carries left/right playback, not an input. Use a Hi-Z USB audio interface, or a CTIA TRRS guitar interface that macOS exposes as External Microphone."
            }
            if let selected = devices.first(where: { $0.id == inputDeviceID }),
               selected.hasInput,
               !selected.isLaptopMic {
                return nil
            }
            return "No external input is detected. Connect a USB audio interface with an instrument/Hi-Z input, or a compatible CTIA TRRS guitar interface."
        }
        if let selected = devices.first(where: { $0.id == inputDeviceID }), !selected.isAnalogInput {
            return "The analog input is “\(analogIn!.name)”, not \(selected.name)."
        }
        if analogOut != nil, let selected = devices.first(where: { $0.id == outputDeviceID }), !selected.isAnalogOutput {
            return "Output is currently \(selected.name). Choose \(analogOut!.name) for headphones, or keep the Mac output if that is intentional."
        }
        return nil
    }

    init() {
        refreshDevices()
        adoptPreferredDevices()
        pushAllParams()
        takes = RecordingStore.loadAll()
        cameraObserver = videoRecorder.cameraDiscovery.observe(\.devices) { @Sendable [weak self] _, _ in
            Task { @MainActor in self?.refreshCameras() }
        }
        restoreRecordPreferences()
        videoTakePanel.onClose = { [weak self] in
            self?.playingTakeID = nil
        }
        hardwareListener = CoreAudioDevices.addHardwareListener { [weak self] in
            guard let self else { return }
            self.handleHardwareChange()
        }
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            Task { @MainActor in
                guard let self,
                      let changedEngine = notification.object as? AVAudioEngine,
                      changedEngine === self.engine,
                      self.isRunning,
                      !self.isStarting else { return }
                self.scheduleReconnect()
            }
        }
    }

    deinit {
        reconnectTask?.cancel()
        if let hardwareListener {
            CoreAudioDevices.removeHardwareListener(hardwareListener)
        }
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
        }
    }

    func refreshDevices() {
        devices = CoreAudioDevices.list()
        if devices.first(where: { $0.id == inputDeviceID && $0.hasInput }) == nil {
            inputDeviceID = CoreAudioDevices.preferredInputID(in: devices)
        }
        if devices.first(where: { $0.id == outputDeviceID && $0.hasOutput }) == nil {
            outputDeviceID = CoreAudioDevices.preferredOutputID(in: devices)
        }
    }

    private func handleHardwareChange() {
        let previousDevices = devices
        let previousInputID = inputDeviceID
        let previousOutputID = outputDeviceID
        let hadAnalogInput = previousDevices.contains(where: \.isAnalogInput)
        let hadAnalogOutput = previousDevices.contains(where: \.isAnalogOutput)

        refreshDevices()

        // Auto-adopt a newly connected analog jack only when the user was on
        // the laptop's built-in path. Never replace an explicitly chosen USB
        // or other external interface.
        if !hadAnalogInput,
           let oldInput = previousDevices.first(where: { $0.id == previousInputID }),
           oldInput.isLaptopMic,
           let analogInput = devices.first(where: \.isAnalogInput) {
            inputDeviceID = analogInput.id
        }
        if !hadAnalogOutput,
           let oldOutput = previousDevices.first(where: { $0.id == previousOutputID }),
           oldOutput.isBuiltInSpeaker,
           let analogOutput = devices.first(where: \.isAnalogOutput) {
            outputDeviceID = analogOutput.id
        }

        guard isRunning, !isStarting else { return }
        if previousInputID != inputDeviceID
            || previousOutputID != outputDeviceID
            || !engine.isRunning {
            scheduleReconnect()
        }
    }

    private func scheduleReconnect() {
        reconnectTask?.cancel()
        reconnectTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 300_000_000)
                try Task.checkCancellation()
                guard let self, !self.isStarting else { return }
                self.isStarting = true
                self.status = "Reconnecting audio…"
                defer { self.isStarting = false }
                self.refreshDevices()
                try self.validateSelectedDevices()
                try await self.startEngine()
            } catch is CancellationError {
                return
            } catch {
                guard let self else { return }
                self.stopEngineOnly()
                self.errorMessage = Self.describeAudioError(error)
                self.status = "Audio disconnected"
            }
        }
    }

    /// Prefer local devices for live monitoring when the system route is wireless.
    private func adoptPreferredDevices() {
        inputDeviceID = CoreAudioDevices.preferredInputID(in: devices)
        outputDeviceID = CoreAudioDevices.preferredOutputID(in: devices)
        if devices.first(where: { $0.id == inputDeviceID })?.isAnalogInput == true {
            // Never default analog to Sum 1+2: the unused jack channel is
            // usually open-ADC hiss, and mixing it in makes static that
            // does not go away when you play or mute.
            inputChannel = 3
            if bufferSize < 256 {
                bufferSize = CoreAudioDevices.clampBuffer(256, device: outputDeviceID)
            }
        }
        let inRate = CoreAudioDevices.currentSampleRate(device: inputDeviceID)
        let hwBuffer = CoreAudioDevices.currentBufferFrameSize(device: outputDeviceID)
        if hwBuffer > 0 {
            bufferSize = CoreAudioDevices.clampBuffer(bufferSize, device: outputDeviceID)
        }
        updateHardwareTiming(sampleRate: inRate)
    }

    func requestPermissionAndBoot() async {
        guard ampMode == .bass, !isStarting else { return }
        isStarting = true
        status = "Connecting…"
        defer { isStarting = false }

        // AVAudioApplication.requestRecordPermission can leave its async
        // continuation suspended on macOS after an ad-hoc development rebuild,
        // even when TCC has already granted this bundle access. Consult the
        // established capture authorization first and prompt only when needed.
        let granted: Bool
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            granted = true
        case .notDetermined:
            // Development-signed macOS builds can present the prompt while
            // never calling this completion handler. Let Core Audio continue
            // opening the route; the request remains active and the engine
            // reports a normal error if access ultimately is not available.
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
            granted = true
        case .denied, .restricted:
            granted = false
        @unknown default:
            granted = false
        }
        if !granted {
            errorMessage = "Microphone access is off. Enable it in System Settings → Privacy & Security → Microphone."
            status = "No microphone access"
            return
        }
        loadBundledDefaultsIfNeeded()
        do {
            try await start()
        } catch {
            errorMessage = Self.describeAudioError(error)
            status = "Couldn't start audio"
        }
    }

    func togglePower() {
        guard ampMode == .bass, !isStarting else { return }
        if isRunning {
            stop()
        } else {
            Task { await requestPermissionAndBoot() }
        }
    }

    func start() async throws {
        refreshDevices()
        try validateSelectedDevices()
        try await startEngine()
    }

    private func startEngine() async throws {
        var lastError: Error?
        // Analog mic + headphones can share a private aggregate. If that
        // device will not open (sandbox, voice isolation, etc.), fall back
        // to the split sink/source path that actually starts on this jack.
        for useAnalogAggregate in [true, false] {
            do {
                try await startEngineOnce(useAnalogAggregate: useAnalogAggregate)
                return
            } catch {
                lastError = error
                stopEngineOnly()
            }
        }
        throw lastError ?? NSError(
            domain: "xzyqrn amp",
            code: 11,
            userInfo: [NSLocalizedDescriptionKey: "Couldn't start audio on this analog route."]
        )
    }

    private func startEngineOnce(useAnalogAggregate: Bool) async throws {
        stopEngineOnly()
        try applyHardware(useAnalogAggregate: useAnalogAggregate)

        try await Task.sleep(nanoseconds: 120_000_000)
        try Task.checkCancellation()
        engine = AVAudioEngine()

        let (inputFormat, outputFormat) = try resolvedIOFormats()
        let dspRate = inputFormat.sampleRate > 1 ? inputFormat.sampleRate : outputFormat.sampleRate
        recorder.prepare(sampleRate: dspRate)
        beatPlayer.select(style: beatStyle, bpm: beatBPM)
        beatPlayer.volume = Float(beatVolume)
        beatPlayer.playing = beatOn

        let state = AudioRenderState(
            processor: processor,
            beatPlayer: beatPlayer,
            recorder: recorder,
            inputBufferFrames: Int(bufferFrames(for: routedInputDevice)),
            engineSampleRate: dspRate,
            inputChannel: inputChannel,
            sharedClock: routeSharesClock
        )
        renderState = state

        let sink = AVAudioSinkNode { _, frameCount, audioBufferList in
            state.mixdown(audioBufferList, frames: Int(frameCount))
            return noErr
        }
        let source = AVAudioSourceNode(format: outputFormat) { _, _, frameCount, audioBufferList in
            state.render(audioBufferList, frames: Int(frameCount))
            return noErr
        }

        engine.attach(sink)
        engine.attach(source)
        sinkNode = sink
        sourceNode = source

        engine.connect(engine.inputNode, to: sink, format: inputFormat)
        engine.connect(source, to: engine.outputNode, format: outputFormat)

        AmpProcessorReset(processor, dspRate, Int32(max(Int(bufferSize), 4096)))
        if let namPath { _ = loadNAM(url: namPath) }
        if let irPath { _ = loadIR(url: irPath) }
        pushAllParams()

        engine.prepare()
        try engine.start()
        isRunning = true
        updateHardwareTiming(sampleRate: dspRate)
        let routeName = analogDuplexRoute
            ? "analog duplex"
            : (devices.first(where: { $0.id == inputDeviceID })?.name ?? "Input")
        status = String(
            format: "Live · %@ · %.0f Hz · %d samples",
            routeName,
            hardwareSampleRate,
            hardwareBuffer
        )
        errorMessage = nil
        startMetering()
    }

    private func resolvedIOFormats() throws -> (AVAudioFormat, AVAudioFormat) {
        _ = engine.outputNode
        _ = engine.inputNode

        let inputHardwareFormat = engine.inputNode.inputFormat(forBus: 0)
        let inputNodeFormat = engine.inputNode.outputFormat(forBus: 0)
        let outputHardwareFormat = engine.outputNode.outputFormat(forBus: 0)
        if inputHardwareFormat.sampleRate < 1 || inputHardwareFormat.channelCount < 1
            || inputNodeFormat.sampleRate < 1 || inputNodeFormat.channelCount < 1 {
            throw NSError(
                domain: "xzyqrn amp",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "No microphone stream yet. Analog iRig shows up as External Microphone. Plug it into the Mac headphone jack, set System Settings → Sound → Input to External Microphone, then power on."]
            )
        }
        if outputHardwareFormat.sampleRate < 1 || outputHardwareFormat.channelCount < 1 {
            throw NSError(
                domain: "xzyqrn amp",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "The selected output has no active audio stream. Reconnect it, then choose it again in xzyqrn amp Settings."]
            )
        }
        if abs(inputNodeFormat.sampleRate - outputHardwareFormat.sampleRate) > 1 {
            throw NSError(
                domain: "xzyqrn amp",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: "Input is running at \(Int(inputNodeFormat.sampleRate)) Hz but output is \(Int(outputHardwareFormat.sampleRate)) Hz. Choose Follow device or set both devices to the same sample rate."]
            )
        }
        guard let inputFormat = AVAudioFormat(
            standardFormatWithSampleRate: inputNodeFormat.sampleRate,
            channels: inputNodeFormat.channelCount
        ), let outputFormat = AVAudioFormat(
            standardFormatWithSampleRate: outputHardwareFormat.sampleRate,
            channels: outputHardwareFormat.channelCount
        ) else {
            throw NSError(
                domain: "xzyqrn amp",
                code: 9,
                userInfo: [NSLocalizedDescriptionKey: "Core Audio couldn't create a stable floating-point stream for this route."]
            )
        }
        return (inputFormat, outputFormat)
    }

    func stop() {
        stop(restoringRoute: nil)
    }

    func physicalAudioRoute(
        _ route: (input: AudioDeviceID, output: AudioDeviceID)
    ) -> (input: AudioDeviceID, output: AudioDeviceID) {
        guard analogAggregateID != 0 else { return route }
        return (route.input == analogAggregateID ? inputDeviceID : route.input,
                route.output == analogAggregateID ? outputDeviceID : route.output)
    }

    func selectAmpMode(_ mode: AmpMode) -> Bool {
        guard mode != ampMode else { return false }
        guard !isRecording, !isFinishingRecording, recordOp == nil else {
            errorMessage = "Finish the current take before switching amps."
            return false
        }
        if mode == .drums {
            do {
                try stopForDrumAmp()
            } catch {
                errorMessage = error.localizedDescription
                return false
            }
            stopTakePlayback()
        }
        ampMode = mode
        return true
    }

    func stopForDrumAmp() throws {
        guard !isRecording, !isFinishingRecording, recordOp == nil else { throw DrumAmpAudio.Failure.bassRecording }
        guard !isStarting else { throw DrumAmpAudio.Failure.bassStarting }
        guard isRunning || analogAggregateID != 0 else { return }
        let route = physicalAudioRoute((CoreAudioDevices.defaultInputID(), CoreAudioDevices.defaultOutputID()))
        stop(restoringRoute: route)
    }

    private func stop(restoringRoute: (input: AudioDeviceID, output: AudioDeviceID)?) {
        reconnectTask?.cancel()
        stopEngineOnly(restoringRoute: restoringRoute)
        status = "Off"
    }

    func setInputChannel(_ channel: Int) {
        inputChannel = channel
        renderState?.inputChannel = channel
    }

    func applyLiveSettings() {
        guard !isStarting else { return }
        Task {
            guard ampMode == .bass, !isStarting else { return }
            let wasRunning = isRunning
            isStarting = true
            status = "Applying audio route…"
            defer { isStarting = false }
            do {
                refreshDevices()
                try validateSelectedDevices()
                if wasRunning {
                    try await startEngine()
                } else {
                    try applyHardware()
                    var routeRate = CoreAudioDevices.currentSampleRate(device: routedOutputDevice)
                    if routeRate < 1 {
                        routeRate = CoreAudioDevices.currentSampleRate(device: routedInputDevice)
                    }
                    updateHardwareTiming(sampleRate: routeRate)
                    status = "Off"
                    errorMessage = nil
                }
            } catch {
                errorMessage = Self.describeAudioError(error)
                status = wasRunning ? "Couldn't restart audio" : "Couldn't apply audio route"
            }
        }
    }

    func pushAllParams() {
        AmpProcessorSetInputGainDb(processor, Float(inputGainDb))
        AmpProcessorSetOutputGainDb(processor, Float(outputGainDb))
        AmpProcessorSetGateThresholdDb(processor, Float(gateThresholdDb))
        AmpProcessorSetBassDb(processor, Float(bassDb))
        AmpProcessorSetMidDb(processor, Float(midDb))
        AmpProcessorSetTrebleDb(processor, Float(trebleDb))
        AmpProcessorSetMidFreqIndex(processor, Int32(midFreqIndex))
        AmpProcessorSetUltraLoOn(processor, ultraLoOn)
        AmpProcessorSetUltraHiOn(processor, ultraHiOn)
        AmpProcessorSetGateOn(processor, gateOn)
        AmpProcessorSetExpanderOn(processor, expanderOn)
        AmpProcessorSetNROn(processor, nrOn)
        AmpProcessorSetNAMOn(processor, namOn)
        AmpProcessorSetCleanAmpOn(processor, cleanAmpOn)
        AmpProcessorSetIROn(processor, irOn)
        AmpProcessorSetEQOn(processor, eqOn)
        AmpProcessorSetBypass(processor, bypass)
        AmpProcessorSetTunerMute(processor, tunerMute)
        AmpProcessorSetCompOn(processor, compOn)
        AmpProcessorSetCompThresholdDb(processor, Float(compThresholdDb))
        AmpProcessorSetCompRatio(processor, Float(compRatio))
        AmpProcessorSetCompMakeupDb(processor, Float(compMakeupDb))
        AmpProcessorSetDriveOn(processor, driveOn)
        AmpProcessorSetDriveAmount(processor, Float(driveAmount))
        AmpProcessorSetDriveTone(processor, Float(driveTone))
        AmpProcessorSetDriveMix(processor, Float(driveMix))
        AmpProcessorSetOctaverOn(processor, octaverOn)
        AmpProcessorSetOctaverMix(processor, Float(octaverMix))
        AmpProcessorSetOctaverTone(processor, Float(octaverTone))
        AmpProcessorSetEnvelopeOn(processor, envelopeOn)
        AmpProcessorSetEnvelopeSensitivity(processor, Float(envelopeSensitivity))
        AmpProcessorSetEnvelopeResonance(processor, Float(envelopeResonance))
        AmpProcessorSetEnvelopeMix(processor, Float(envelopeMix))
        AmpProcessorSetUtilityFilterOn(processor, utilityFilterOn)
        AmpProcessorSetHighPassHz(processor, Float(highPassHz))
        AmpProcessorSetLowPassHz(processor, Float(lowPassHz))
        AmpProcessorSetChorusOn(processor, chorusOn)
        AmpProcessorSetChorusRate(processor, Float(chorusRate))
        AmpProcessorSetChorusDepth(processor, Float(chorusDepth))
        AmpProcessorSetChorusMix(processor, Float(chorusMix))
        AmpProcessorSetDelayOn(processor, delayOn)
        AmpProcessorSetDelayTimeMs(processor, Float(delayTimeMs))
        AmpProcessorSetDelayFeedback(processor, Float(delayFeedback))
        AmpProcessorSetDelayMix(processor, Float(delayMix))
        AmpProcessorSetReverbOn(processor, reverbOn)
        AmpProcessorSetReverbSize(processor, Float(reverbSize))
        AmpProcessorSetReverbDamp(processor, Float(reverbDamp))
        AmpProcessorSetReverbMix(processor, Float(reverbMix))
        beatPlayer.select(style: beatStyle, bpm: beatBPM)
        beatPlayer.volume = Float(beatVolume)
        beatPlayer.playing = beatOn && isRunning
        recorder.recordBassOnly = recordBassOnly
        updateEstimatedLatency()
    }

    @discardableResult
    func loadNAM(url: URL) -> Bool {
        if Self.isBundledCleanNAM(url.lastPathComponent) {
            useCleanAmp()
            return true
        }
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        var err = [CChar](repeating: 0, count: 512)
        let ok = AmpProcessorLoadNAM(processor, url.path, &err, Int32(err.count))
        if ok {
            cleanAmpOn = false
            namOn = true
            namPath = url
            namName = url.deletingPathExtension().lastPathComponent
            rememberExternalResource(url, kind: .nam)
            errorMessage = nil
            pushAllParams()
        } else {
            let message = String(cString: err)
            errorMessage = message.isEmpty ? "Couldn't load that .nam capture." : message
        }
        return ok
    }

    @discardableResult
    func loadIR(url: URL) -> Bool {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        do {
            let file = try AVAudioFile(forReading: url)
            let frames = AVAudioFrameCount(file.length)
            guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames) else {
                errorMessage = "That IR file is empty."
                return false
            }
            try file.read(into: buffer)
            guard let channels = buffer.floatChannelData else { return false }
            let n = Int(buffer.frameLength)
            var mono = [Float](repeating: 0, count: n)
            let chCount = Int(buffer.format.channelCount)
            for i in 0..<n {
                var sum: Float = 0
                for c in 0..<chCount { sum += channels[c][i] }
                mono[i] = sum / Float(max(chCount, 1))
            }
            let ok = AmpProcessorLoadIR(processor, mono, Int32(n), file.processingFormat.sampleRate)
            if ok {
                irPath = url
                irName = url.deletingPathExtension().lastPathComponent
                rememberExternalResource(url, kind: .ir)
                errorMessage = nil
            } else {
                errorMessage = "Couldn't load that cabinet IR."
            }
            return ok
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func unloadNAM() {
        AmpProcessorUnloadNAM(processor)
        namPath = nil
        namName = cleanAmpOn ? Self.cleanAmpName : Self.passthroughAmpName
        currentNAMBookmark = nil
        UserDefaults.standard.removeObject(forKey: Self.lastNAMBookmarkKey)
    }

    func clearNAMToPassthrough() {
        cleanAmpOn = false
        namOn = false
        unloadNAM()
        pushAllParams()
    }

    func useCleanAmp() {
        unloadNAM()
        cleanAmpOn = true
        namOn = true
        namName = Self.cleanAmpName
        pushAllParams()
    }

    static func isBundledCleanNAM(_ file: String) -> Bool {
        let name = URL(fileURLWithPath: file).deletingPathExtension().lastPathComponent.lowercased()
        return name.isEmpty || name == "clean-bypass" || name == "xzyqrn-clean" || name == "xzyqrn clean"
    }

    func unloadIR() {
        AmpProcessorUnloadIR(processor)
        irPath = nil
        irName = "No cabinet"
        currentIRBookmark = nil
        UserDefaults.standard.removeObject(forKey: Self.lastIRBookmarkKey)
    }

    func clearClips() {
        AmpProcessorClearClips(processor)
        liveMetrics.levels.inputClip = false
        liveMetrics.levels.outputClip = false
        liveMetrics.diagnostics.clipping = false
    }

    func applyPreset(_ preset: AmpPreset) {
        var resourceErrors: [String] = []
        selectedPresetID = preset.id
        // Selecting a preset means the user wants to hear that processing
        // chain. Leaving global bypass engaged made every preset appear inert.
        bypass = false
        inputGainDb = preset.inputGainDb
        outputGainDb = preset.outputGainDb
        gateThresholdDb = preset.gateThresholdDb
        bassDb = preset.bassDb
        midDb = preset.midDb
        trebleDb = preset.trebleDb
        gateOn = preset.gateOn
        expanderOn = preset.expanderOn
        nrOn = preset.nrOn
        namOn = preset.namOn
        cleanAmpOn = preset.cleanAmpOn
        irOn = preset.irOn
        eqOn = preset.eqOn
        compOn = preset.compOn
        compThresholdDb = preset.compThresholdDb
        compRatio = preset.compRatio
        compMakeupDb = preset.compMakeupDb
        driveOn = preset.driveOn
        driveAmount = preset.driveAmount
        driveTone = preset.driveTone
        driveMix = preset.driveMix
        octaverOn = preset.octaverOn
        octaverMix = preset.octaverMix
        octaverTone = preset.octaverTone
        envelopeOn = preset.envelopeOn
        envelopeSensitivity = preset.envelopeSensitivity
        envelopeResonance = preset.envelopeResonance
        envelopeMix = preset.envelopeMix
        utilityFilterOn = preset.utilityFilterOn
        highPassHz = preset.highPassHz
        lowPassHz = preset.lowPassHz
        chorusOn = preset.chorusOn
        chorusRate = preset.chorusRate
        chorusDepth = preset.chorusDepth
        chorusMix = preset.chorusMix
        delayOn = preset.delayOn
        delayTimeMs = preset.delayTimeMs
        delayFeedback = preset.delayFeedback
        delayMix = preset.delayMix
        reverbOn = preset.reverbOn
        reverbSize = preset.reverbSize
        reverbDamp = preset.reverbDamp
        reverbMix = preset.reverbMix
        midFreqIndex = preset.midFreqIndex
        ultraLoOn = preset.ultraLoOn
        ultraHiOn = preset.ultraHiOn
        if !preset.irFile.isEmpty {
            selectedCabinet = preset.irFile
        }
        pushAllParams()
        if let bookmark = preset.namBookmark {
            if let url = resolveBookmark(bookmark, refreshKey: Self.lastNAMBookmarkKey) {
                if !loadNAM(url: url) {
                    resourceErrors.append("Capture “\(preset.namFile)” could not be loaded: \(errorMessage ?? "unknown error")")
                    unloadNAM()
                }
            } else {
                unloadNAM()
                resourceErrors.append("Capture “\(preset.namFile)” is no longer available. Reconnect it and save the preset again.")
            }
        } else if Self.isBundledCleanNAM(preset.namFile) || preset.namFile.isEmpty {
            if preset.cleanAmpOn {
                useCleanAmp()
            } else {
                cleanAmpOn = false
                unloadNAM()
                pushAllParams()
            }
        } else if let nam = bundledURL(preset.namFile, ext: "nam", sub: "Models") {
            if !loadNAM(url: nam) {
                resourceErrors.append("Capture “\(preset.namFile)” could not be loaded: \(errorMessage ?? "unknown error")")
                unloadNAM()
            }
        } else {
            unloadNAM()
            resourceErrors.append("Capture “\(preset.namFile)” is missing from the app.")
        }
        if let bookmark = preset.irBookmark {
            if let url = resolveBookmark(bookmark, refreshKey: Self.lastIRBookmarkKey) {
                if !loadIR(url: url) {
                    resourceErrors.append("Cabinet “\(preset.irFile)” could not be loaded: \(errorMessage ?? "unknown error")")
                    unloadIR()
                }
            } else {
                unloadIR()
                resourceErrors.append("Cabinet “\(preset.irFile)” is no longer available. Reconnect it and save the preset again.")
            }
        } else if preset.irFile.isEmpty {
            unloadIR()
        } else if let ir = bundledURL(preset.irFile, ext: "wav", sub: "IRs") {
            if !loadIR(url: ir) {
                resourceErrors.append("Cabinet “\(preset.irFile)” could not be loaded: \(errorMessage ?? "unknown error")")
                unloadIR()
            }
        } else {
            unloadIR()
            resourceErrors.append("Cabinet “\(preset.irFile)” is missing from the app.")
        }
        if !resourceErrors.isEmpty {
            errorMessage = resourceErrors.joined(separator: "\n")
        }
    }

    func selectCabinetNamed(_ name: String) {
        selectedCabinet = name
        if let ir = bundledURL(name, ext: "wav", sub: "IRs") {
            _ = loadIR(url: ir)
        }
    }

    func savePreset(named name: String) {
        let preset = AmpPreset(
            id: UUID().uuidString,
            name: name,
            inputGainDb: inputGainDb,
            outputGainDb: outputGainDb,
            gateThresholdDb: gateThresholdDb,
            bassDb: bassDb,
            midDb: midDb,
            trebleDb: trebleDb,
            gateOn: gateOn,
            expanderOn: expanderOn,
            nrOn: nrOn,
            namOn: namOn,
            cleanAmpOn: cleanAmpOn,
            irOn: irOn,
            eqOn: eqOn,
            namFile: namPath?.lastPathComponent ?? "",
            irFile: irPath?.lastPathComponent ?? selectedCabinet,
            namBookmark: currentNAMBookmark,
            irBookmark: currentIRBookmark,
            compOn: compOn,
            compThresholdDb: compThresholdDb,
            compRatio: compRatio,
            compMakeupDb: compMakeupDb,
            driveOn: driveOn,
            driveAmount: driveAmount,
            driveTone: driveTone,
            driveMix: driveMix,
            octaverOn: octaverOn,
            octaverMix: octaverMix,
            octaverTone: octaverTone,
            envelopeOn: envelopeOn,
            envelopeSensitivity: envelopeSensitivity,
            envelopeResonance: envelopeResonance,
            envelopeMix: envelopeMix,
            utilityFilterOn: utilityFilterOn,
            highPassHz: highPassHz,
            lowPassHz: lowPassHz,
            chorusOn: chorusOn,
            chorusRate: chorusRate,
            chorusDepth: chorusDepth,
            chorusMix: chorusMix,
            delayOn: delayOn,
            delayTimeMs: delayTimeMs,
            delayFeedback: delayFeedback,
            delayMix: delayMix,
            reverbOn: reverbOn,
            reverbSize: reverbSize,
            reverbDamp: reverbDamp,
            reverbMix: reverbMix,
            midFreqIndex: midFreqIndex,
            ultraLoOn: ultraLoOn,
            ultraHiOn: ultraHiOn
        )
        PresetStore.save(preset)
        presets = AmpPreset.bundled + PresetStore.loadAll()
        selectedPresetID = preset.id
    }

    private func loadBundledDefaultsIfNeeded() {
        presets = AmpPreset.bundled + PresetStore.loadAll()
        unloadNAM()
        unloadIR()
        if let practice = presets.first(where: { $0.id == "practice" }) {
            applyPreset(practice)
        }
    }

    private enum ExternalResourceKind {
        case nam
        case ir
    }

    private func rememberExternalResource(_ url: URL, kind: ExternalResourceKind) {
        let bookmark: Data?
        if isBundledResource(url) {
            bookmark = nil
        } else {
            bookmark = try? url.bookmarkData(
                options: .withSecurityScope,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        }

        let key: String
        switch kind {
        case .nam:
            currentNAMBookmark = bookmark
            key = Self.lastNAMBookmarkKey
        case .ir:
            currentIRBookmark = bookmark
            key = Self.lastIRBookmarkKey
        }
        if let bookmark {
            UserDefaults.standard.set(bookmark, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private func resolveBookmark(_ data: Data, refreshKey: String? = nil) -> URL? {
        var stale = false
        guard let url = try? URL(
            resolvingBookmarkData: data,
            options: .withSecurityScope,
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        ) else {
            if let refreshKey { UserDefaults.standard.removeObject(forKey: refreshKey) }
            return nil
        }
        if stale,
           let refreshed = try? url.bookmarkData(
               options: .withSecurityScope,
               includingResourceValuesForKeys: nil,
               relativeTo: nil
           ), let refreshKey {
            UserDefaults.standard.set(refreshed, forKey: refreshKey)
        }
        return url
    }

    private func isBundledResource(_ url: URL) -> Bool {
        let bundlePath = Bundle.main.bundleURL.standardizedFileURL.path + "/"
        return url.standardizedFileURL.path.hasPrefix(bundlePath)
    }

    private func bundledURL(_ name: String, ext: String, sub: String) -> URL? {
        let stem = name.hasSuffix(".\(ext)") ? String(name.dropLast(ext.count + 1)) : name
        return Bundle.main.url(forResource: stem, withExtension: ext, subdirectory: sub)
            ?? Bundle.main.url(forResource: stem, withExtension: ext)
    }

    private func applyHardware(useAnalogAggregate: Bool = true) throws {
        try validateSelectedDevices()
        analogDuplexRoute = false
        analogAggregateID = 0
        CoreAudioDevices.destroyAnalogAggregate()

        let alignedRate = try alignedSampleRate()
        if let alignedRate {
            CoreAudioDevices.setSampleRate(alignedRate, device: inputDeviceID)
            if outputDeviceID != inputDeviceID {
                CoreAudioDevices.setSampleRate(alignedRate, device: outputDeviceID)
            }
        }

        var routeInput = inputDeviceID
        var routeOutput = outputDeviceID
        if useAnalogAggregate,
           let input = devices.first(where: { $0.id == inputDeviceID }),
           let output = devices.first(where: { $0.id == outputDeviceID }),
           input.id != output.id,
           input.isAnalogInput,
           output.isAnalogOutput,
           let aggregate = CoreAudioDevices.createAnalogAggregate(inputUID: input.uid, outputUID: output.uid) {
            analogAggregateID = aggregate
            analogDuplexRoute = true
            routeInput = aggregate
            routeOutput = aggregate
        }

        // One AUHAL cannot hold an input-only device and a different
        // output-only device. Analog mic + headphones become one private
        // aggregate first, then both defaults point at that duplex device.
        try check(
            CoreAudioDevices.setDefaultInput(routeInput),
            action: "select \(inputLabel) as input"
        )
        try check(
            CoreAudioDevices.setDefaultOutput(routeOutput),
            action: "select \(outputLabel) as output"
        )

        CoreAudioDevices.setBufferFrameSize(bufferSize, device: routeInput)
        if routeOutput != routeInput {
            CoreAudioDevices.setBufferFrameSize(bufferSize, device: routeOutput)
        }
    }

    private func alignedSampleRate() throws -> Double? {
        if sampleRate > 1 {
            guard CoreAudioDevices.supportsSampleRate(sampleRate, device: inputDeviceID),
                  CoreAudioDevices.supportsSampleRate(sampleRate, device: outputDeviceID) else {
                throw NSError(
                    domain: "xzyqrn amp",
                    code: 5,
                    userInfo: [NSLocalizedDescriptionKey: "Both selected devices must support \(Int(sampleRate)) Hz. Choose Follow device or another rate."]
                )
            }
            return sampleRate
        }

        let inputRate = CoreAudioDevices.currentSampleRate(device: inputDeviceID)
        let outputRate = CoreAudioDevices.currentSampleRate(device: outputDeviceID)
        if inputRate > 1, outputRate > 1, abs(inputRate - outputRate) <= 1 {
            return nil
        }
        let candidates = [outputRate, inputRate, 48_000, 44_100, 96_000].filter { $0 > 1 }
        if let common = candidates.first(where: {
            CoreAudioDevices.supportsSampleRate($0, device: inputDeviceID)
                && CoreAudioDevices.supportsSampleRate($0, device: outputDeviceID)
        }) {
            return common
        }
        throw NSError(
            domain: "xzyqrn amp",
            code: 6,
            userInfo: [NSLocalizedDescriptionKey: "The selected input and output do not share a sample rate. Choose a matched pair in Audio MIDI Setup."]
        )
    }

    private func validateSelectedDevices() throws {
        guard inputDeviceID != 0,
              devices.contains(where: { $0.id == inputDeviceID && $0.hasInput }) else {
            throw NSError(
                domain: "xzyqrn amp",
                code: 7,
                userInfo: [NSLocalizedDescriptionKey: "No usable input is selected. Reconnect the bass interface and choose it in xzyqrn amp Settings."]
            )
        }
        guard outputDeviceID != 0,
              devices.contains(where: { $0.id == outputDeviceID && $0.hasOutput }) else {
            throw NSError(
                domain: "xzyqrn amp",
                code: 8,
                userInfo: [NSLocalizedDescriptionKey: "No usable output is selected. Reconnect your headphones and choose them in xzyqrn amp Settings."]
            )
        }
    }

    private var routedInputDevice: AudioDeviceID {
        analogAggregateID == 0 ? inputDeviceID : analogAggregateID
    }

    private var routedOutputDevice: AudioDeviceID {
        analogAggregateID == 0 ? outputDeviceID : analogAggregateID
    }

    private var routeSharesClock: Bool {
        routedInputDevice == routedOutputDevice
    }

    private func bufferFrames(for device: AudioDeviceID) -> UInt32 {
        let frames = CoreAudioDevices.currentBufferFrameSize(device: device)
        return frames > 0 ? frames : bufferSize
    }

    private func updateHardwareTiming(sampleRate: Double) {
        if sampleRate > 1 { hardwareSampleRate = sampleRate }
        let inputBuffer = bufferFrames(for: routedInputDevice)
        let outputBuffer = bufferFrames(for: routedOutputDevice)
        hardwareBuffer = outputBuffer
        let target = AmpAudioFIFOTargetFrames(Int32(outputBuffer), Int32(inputBuffer), routeSharesClock)
        let queuedFrames = Int(target) - Int(outputBuffer)
        baseMonitoringFrames = Int(inputBuffer) + Int(outputBuffer) + queuedFrames
            + CoreAudioDevices.signalDelayFrames(device: routedInputDevice, scope: kAudioDevicePropertyScopeInput)
            + CoreAudioDevices.signalDelayFrames(device: routedOutputDevice, scope: kAudioDevicePropertyScopeOutput)
        updateEstimatedLatency()
    }

    private func updateEstimatedLatency() {
        guard baseMonitoringFrames > 0 else { return }
        let noiseReductionFrames = nrOn && !bypass ? Int(AmpProcessorNoiseReductionLatencyFrames()) : 0
        let estimate = 1000 * Double(baseMonitoringFrames + noiseReductionFrames) / hardwareSampleRate
        if latencyMs != estimate { latencyMs = estimate }
    }

    private func check(_ status: OSStatus, action: String) throws {
        guard status == noErr else {
            throw NSError(
                domain: NSOSStatusErrorDomain,
                code: Int(status),
                userInfo: [NSLocalizedDescriptionKey: "Core Audio couldn't \(action) (\(status))."]
            )
        }
    }

    private static func describeAudioError(_ error: Error) -> String {
        let ns = error as NSError
        if ns.code == -10875 || ns.code == -10863 {
            return "The headphone jack didn’t initialize. Analog iRig is not listed as “iRig” — use External Microphone in, Headphones out. Leave sample rate on Follow device. Headphones stay in the iRig."
        }
        if ns.code == -3000 {
            return "Couldn't open the audio engine. Unplug and replug the iRig, then power on. If this keeps happening, leave Input on External Microphone and Output on External Headphones."
        }
        if ns.domain == NSOSStatusErrorDomain || ns.domain.contains("avfaudio") || ns.domain.contains("coreaudio") {
            return ns.localizedDescription
        }
        return ns.localizedDescription
    }

    private func startMetering() {
        meterTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0 / 24.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.tickMeters()
            }
        }
        meterTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func tickMeters() {
        let meters = AmpProcessorGetMeters(processor)
        let levels = AmpLiveMetrics.Levels(
            inputPeak: Double(meters.inputPeak), outputPeak: Double(meters.outputPeak),
            inputClip: meters.inputClip, outputClip: meters.outputClip
        )
        if levels != liveMetrics.levels { liveMetrics.levels = levels }
        let pitch = AmpLiveMetrics.Pitch(hz: Double(meters.tunerHz), confidence: Double(meters.tunerConfidence))
        if pitch != liveMetrics.pitch { liveMetrics.pitch = pitch }
        refreshRecordingMetrics()

        var next = liveMetrics.diagnostics
        next.inputRmsDb = Double(meters.inputRmsDb)
        next.inputPeakDb = Double(meters.inputPeakDb)
        next.noiseFloorDb = Double(meters.noiseFloorDb)
        next.clipping = meters.inputClip || meters.outputClip

        if analogDuplexRoute {
            next.clockCondition = "Analog duplex · one clock"
        } else if inputDeviceID == outputDeviceID {
            next.clockCondition = "Shared device"
        } else {
            next.clockCondition = "Separate devices"
        }
        if let renderState {
            let fifo = renderState.fifoStats()
            let underflowDelta = fifo.underflowFrames &- lastFIFOUnderflowFrames
            let overflowDelta = fifo.overflowFrames &- lastFIFOOverflowFrames
            if underflowDelta > UInt64(max(hardwareBuffer, 64)) {
                next.message = "Output is starving: raise the buffer to 256 or 512 samples. This causes clicks, not cable hiss."
            } else if overflowDelta > UInt64(max(hardwareBuffer, 64)) {
                next.message = "Input and output clocks are drifting. Use the same interface for both."
            } else if meters.inputClip {
                next.message = "The analog input is clipping. Lower the bass/interface output or input level."
            } else if pitch.confidence > 0.2, pitch.hz > 47, pitch.hz < 53 {
                next.message = String(format: "Idle input is 50 Hz mains hum (tuner %.1f Hz), not a bass note. Unplug the charger to compare. Practice Clean notches 50/60 Hz so this does not hold the path open.", pitch.hz)
            } else if pitch.confidence > 0.2, pitch.hz > 57, pitch.hz < 63 {
                next.message = String(format: "Idle input is 60 Hz mains hum (tuner %.1f Hz), not a bass note. Unplug the charger to compare. Practice Clean notches 50/60 Hz so this does not hold the path open.", pitch.hz)
            } else if next.noiseFloorDb > -50 {
                next.message = "Hardware path likely noisy. Check bass, cable, iRig, grounding, charger, and input gain."
            } else if next.noiseFloorDb > -60 {
                next.message = "Usable but noisy analog floor. Try another cable and unplug the Mac charger as a comparison."
            } else if next.noiseFloorDb > -70 {
                next.message = "Good analog noise floor. Remaining hiss is more likely hardware than the Practice Clean path."
            } else if next.noiseFloorDb > -115 {
                next.message = "Excellent analog noise floor."
            } else {
                next.message = "Measuring idle input… stop playing for about one second."
            }
            lastFIFOUnderflowFrames = fifo.underflowFrames
            lastFIFOOverflowFrames = fifo.overflowFrames
        }
        if next != liveMetrics.diagnostics { liveMetrics.diagnostics = next }
    }

    func applyPedalPreset(_ preset: PedalFactoryPreset) {
        switch preset.pedal {
        case "comp":
            compOn = true
            if let v = preset.values["compThresholdDb"] { compThresholdDb = v }
            if let v = preset.values["compRatio"] { compRatio = v }
            if let v = preset.values["compMakeupDb"] { compMakeupDb = v }
        case "drive":
            driveOn = true
            if let v = preset.values["driveAmount"] { driveAmount = v }
            if let v = preset.values["driveTone"] { driveTone = v }
            if let v = preset.values["driveMix"] { driveMix = v }
        case "octaver":
            octaverOn = true
            if let v = preset.values["octaverMix"] { octaverMix = v }
            if let v = preset.values["octaverTone"] { octaverTone = v }
        case "envelope":
            envelopeOn = true
            if let v = preset.values["envelopeSensitivity"] { envelopeSensitivity = v }
            if let v = preset.values["envelopeResonance"] { envelopeResonance = v }
            if let v = preset.values["envelopeMix"] { envelopeMix = v }
        case "filter":
            utilityFilterOn = true
            if let v = preset.values["highPassHz"] { highPassHz = v }
            if let v = preset.values["lowPassHz"] { lowPassHz = v }
        case "chorus":
            chorusOn = true
            if let v = preset.values["chorusRate"] { chorusRate = v }
            if let v = preset.values["chorusDepth"] { chorusDepth = v }
            if let v = preset.values["chorusMix"] { chorusMix = v }
        case "delay":
            delayOn = true
            if let v = preset.values["delayTimeMs"] { delayTimeMs = v }
            if let v = preset.values["delayFeedback"] { delayFeedback = v }
            if let v = preset.values["delayMix"] { delayMix = v }
        case "reverb":
            reverbOn = true
            if let v = preset.values["reverbSize"] { reverbSize = v }
            if let v = preset.values["reverbDamp"] { reverbDamp = v }
            if let v = preset.values["reverbMix"] { reverbMix = v }
        default:
            break
        }
        pushAllParams()
    }

    func setBeatStyle(_ style: BeatStyle) {
        beatStyle = style
        beatPlayer.select(style: style, bpm: beatBPM)
    }

    func setBeatBPM(_ bpm: Double) {
        beatBPM = min(max(bpm, 40), 240)
        beatPlayer.select(style: beatStyle, bpm: beatBPM)
    }

    func tapBeatTempo() {
        let now = ProcessInfo.processInfo.systemUptime
        defer { lastTempoTap = now }
        guard let lastTempoTap else { return }
        let interval = now - lastTempoTap
        guard interval >= 0.25, interval <= 1.5 else { return }
        setBeatBPM(60.0 / interval)
    }

    func increasePracticeTempo() {
        setBeatBPM(min(240, beatBPM + practiceIncreaseStep))
    }

    func setBeatVolume(_ value: Double) {
        beatVolume = value
        beatPlayer.volume = Float(value)
    }

    func toggleBeat() {
        guard ampMode == .bass else { return }
        beatOn.toggle()
        beatPlayer.playing = beatOn && isRunning
        if beatOn && !isRunning {
            togglePower()
        }
    }

    var canRecord: Bool { ampMode == .bass ? isRunning : isDrumMonitoring }

    func drumMonitoringStarted(sampleRate: Double) {
        recorder.prepare(sampleRate: sampleRate)
        isDrumMonitoring = true
    }

    func drumMonitoringStopped() {
        isDrumMonitoring = false
        if isRecording {
            enqueueRecordOp { await self.stopRecordingAndFinalize() }
        }
    }

    func refreshRecordingMetrics() {
        guard isRecording else { return }
        let recording = AmpLiveMetrics.Recording(elapsed: recorder.elapsed, peak: Double(recorder.peak))
        if recording != liveMetrics.recording { liveMetrics.recording = recording }
    }

    func toggleRecord() {
        if isFinishingRecording { return }
        if isRecording {
            enqueueRecordOp { await self.stopRecordingAndFinalize() }
            return
        }
        if recordOp != nil {
            stopAfterStart = true
            return
        }
        guard canRecord else {
            errorMessage = ampMode == .drums ? "Start monitoring before recording." : "Power on before recording."
            return
        }
        stopAfterStart = false
        enqueueRecordOp { await self.startRecording() }
    }

    func setRecordMode(_ mode: RecordMode) {
        guard mode != recordMode, !isRecording, !isFinishingRecording, recordOp == nil else { return }
        recordMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: Self.recordModeKey)
        if mode == .video {
            Task { await prepareVideoMode() }
        } else {
            stopVideoSources()
        }
    }

    func toggleCamera(_ id: String) {
        guard cameras.contains(where: { $0.id == id }) else { return }
        var selection = selectedCameraIDs
        if let index = selection.firstIndex(of: id) {
            selection.remove(at: index)
        } else {
            selection.append(id)
        }
        preferredCameraIDs = selection
        UserDefaults.standard.set(selection, forKey: Self.cameraIDsKey)
        refreshCameras()
    }

    func refreshCameras() {
        updateCameraList()
        guard recordMode == .video else { return }
        updateVideoLayout()
        Task { await prepareVideoMode(presentErrors: false) }
    }

    private func updateCameraList() {
        let available = videoRecorder.cameras()
        if cameras != available { cameras = available }
        let preferred = preferredCameraIDs?.filter { id in available.contains(where: { $0.id == id }) } ?? []
        let ids = preferred.isEmpty && preferredCameraIDs != []
            ? Array(available.map(\.id).prefix(1)) : preferred
        if ids != selectedCameraIDs {
            selectedCameraIDs = ids
            cameraRevision += 1
        }
    }

    func chooseScreen() {
        guard recordMode == .video else { return }
        screenCapture.choose()
    }

    func stopScreenSharing() {
        screenCapture.stop()
    }

    func setCameraFrame(_ frame: CGRect, for id: VideoSourceID) {
        guard case .camera = id, videoLayers.contains(where: { $0.id == id }) else { return }
        videoFrames[id] = VideoComposition.cameraFrame(frame)
        updateVideoLayout()
    }

    func resetVideoLayout() {
        videoFrames.removeAll()
        updateVideoLayout()
    }

    private func updateVideoLayout() {
        let next = VideoComposition.layout(
            cameras: selectedCameraIDs.compactMap { id in cameras.first { $0.id == id } },
            showsScreen: isSharingScreen,
            frames: videoFrames
        )
        guard videoLayers != next else { return }
        videoLayers = next
        videoRecorder.setLayout(next)
    }

    private func stopVideoSources() {
        cameraRevision += 1
        screenCapture.stop()
        videoRecorder.stopCameras()
        videoRecorder.setLayout([])
        videoLayers = []
        videoSourceMessage = nil
    }

    func applyRecordSource() {
        guard ampMode == .bass else { return }
        recorder.recordBassOnly = recordBassOnly
        guard isRecording else { return }
        if recordBassOnly {
            outputTap.stop()
        } else {
            beginSystemOutputCaptureIfNeeded()
        }
    }

    func playTake(_ take: RecordingTake) {
        stopTakePlayback()
        if take.isVideo {
            playingTakeID = take.id
            videoTakePanel.show(take: take)
            return
        }
        do {
            let accessing = take.url.startAccessingSecurityScopedResource()
            defer { if accessing { take.url.stopAccessingSecurityScopedResource() } }
            let player = try AVAudioPlayer(contentsOf: take.url)
            let delegate = TakePlaybackDelegate()
            delegate.onFinish = { [weak self, weak player] in
                Task { @MainActor in
                    guard let self, self.takePlayer === player else { return }
                    self.stopTakePlayback()
                }
            }
            player.delegate = delegate
            player.prepareToPlay()
            if player.play() {
                takePlayer = player
                takePlaybackDelegate = delegate
                playingTakeID = take.id
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func stopTakePlayback() {
        takePlayer?.stop()
        takePlayer = nil
        takePlaybackDelegate = nil
        playingTakeID = nil
        videoTakePanel.close()
    }

    func deleteTake(_ take: RecordingTake) {
        if playingTakeID == take.id { stopTakePlayback() }
        RecordingStore.delete(take)
        takes = RecordingStore.loadAll()
    }

    func revealTake(_ take: RecordingTake) {
        NSWorkspace.shared.activateFileViewerSelecting([take.url])
    }

    func revealRecordingsFolder() {
        if let dir = try? RecordingStore.directory() {
            NSWorkspace.shared.open(dir)
        }
    }

    func exportTake(_ take: RecordingTake) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = take.isVideo ? [.quickTimeMovie, .mpeg4Movie] : [.wav]
        panel.nameFieldStringValue = take.url.lastPathComponent
        panel.canCreateDirectories = true
        panel.begin { [weak self] response in
            guard response == .OK, let dest = panel.url else { return }
            do {
                try RecordingStore.export(take, to: dest)
            } catch {
                Task { @MainActor in
                    self?.errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func enqueueRecordOp(_ work: @escaping () async -> Void) {
        guard recordOp == nil else { return }
        recordOp = Task { @MainActor in
            await work()
            self.recordOp = nil
        }
    }

    private func startRecording() async {
        do {
            guard canRecord else {
                stopAfterStart = false
                return
            }
            if recordMode == .video {
                let hasVideoSource = await prepareVideoMode()
                guard canRecord, recordMode == .video, hasVideoSource else {
                    stopAfterStart = false
                    return
                }
            }
            let takeURL = try RecordingStore.newURL(mode: recordMode)
            let audioURL = recordMode == .video
                ? RecordingStore.temporaryAudioURL(matching: takeURL)
                : takeURL
            recorder.recordBassOnly = ampMode == .drums || recordBassOnly
            if recordMode == .video {
                recorder.videoSink = videoRecorder
                try videoRecorder.startWriting(to: takeURL, sampleRate: recorder.sampleRate)
            } else {
                recorder.videoSink = nil
            }
            try recorder.start(url: audioURL)
            pendingVideoURL = recordMode == .video ? takeURL : nil
            pendingAudioURL = audioURL
            audioIsTemporary = recordMode == .video
            isRecording = true
            errorMessage = nil
            liveMetrics.recording = .init()
            beginSystemOutputCaptureIfNeeded()
            if stopAfterStart {
                stopAfterStart = false
                await stopRecordingAndFinalize()
            }
        } catch {
            stopAfterStart = false
            recorder.videoSink = nil
            videoRecorder.abortWriting()
            pendingVideoURL = nil
            pendingAudioURL = nil
            audioIsTemporary = false
            errorMessage = error.localizedDescription
        }
    }

    private func stopRecordingAndFinalize() async {
        guard isRecording, !isFinishingRecording else { return }
        isFinishingRecording = recordMode == .video
        outputTap.stop()
        recorder.stop()
        recorder.videoSink = nil
        isRecording = false
        liveMetrics.recording.elapsed = recorder.elapsed
        await finalizeVideoTake()
        isFinishingRecording = false
        refreshCameras()
        takes = RecordingStore.loadAll()
    }

    private func finalizeVideoTake() async {
        guard let videoURL = pendingVideoURL else {
            pendingAudioURL = nil
            audioIsTemporary = false
            return
        }
        let audioURL = pendingAudioURL
        let keepAudioIfVideoFails = audioIsTemporary
        pendingVideoURL = nil
        pendingAudioURL = nil
        audioIsTemporary = false
        let restoredStatus = status
        status = "Finishing video…"
        let result = await videoRecorder.finishWriting()
        switch result {
        case .success:
            if keepAudioIfVideoFails, let audioURL {
                try? FileManager.default.removeItem(at: audioURL)
            }
        case .noVideoFrames:
            if let audioURL {
                await promoteAudioTake(from: audioURL, fallbackName: videoURL)
            }
            try? FileManager.default.removeItem(at: videoURL)
            errorMessage = "No video frames arrived. Saved an audio take instead."
        case .failed(let message):
            if let audioURL {
                await promoteAudioTake(from: audioURL, fallbackName: videoURL)
            }
            try? FileManager.default.removeItem(at: videoURL)
            errorMessage = "\(message) Saved an audio take instead."
        }
        status = isRunning ? restoredStatus : "Off"
    }

    private func promoteAudioTake(from tempURL: URL, fallbackName videoURL: URL) async {
        let dest = videoURL.deletingPathExtension().appendingPathExtension("wav")
        do {
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            if FileManager.default.fileExists(atPath: tempURL.path) {
                try FileManager.default.moveItem(at: tempURL, to: dest)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @discardableResult
    func prepareVideoMode(presentErrors: Bool = true) async -> Bool {
        guard recordMode == .video else { return false }
        updateCameraList()
        updateVideoLayout()
        let revision = cameraRevision
        let ids = selectedCameraIDs
        let granted = ids.isEmpty ? true : await requestCameraAccess()
        guard revision == cameraRevision, recordMode == .video else { return false }
        let failures = await videoRecorder.configureCameras(granted ? ids : [])
        guard revision == cameraRevision, recordMode == .video else { return false }

        let message: String?
        if !granted {
            message = "Camera access is off. Enable it in System Settings → Privacy & Security → Camera."
        } else if !failures.isEmpty {
            message = "Couldn’t open " + failures.joined(separator: ", ") + "."
        } else {
            message = nil
        }
        if videoSourceMessage != message { videoSourceMessage = message }
        let hasSource = isSharingScreen || (granted && ids.count > failures.count)
        if !hasSource && presentErrors && (message != nil || recordOp != nil) {
            errorMessage = message ?? "Select a camera or share a screen under Video → Sources."
        }
        return hasSource
    }

    private func requestCameraAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { cont in
                AVCaptureDevice.requestAccess(for: .video) { granted in
                    cont.resume(returning: granted)
                }
            }
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    private func restoreRecordPreferences() {
        if let raw = UserDefaults.standard.string(forKey: Self.recordModeKey),
           let mode = RecordMode(rawValue: raw) {
            recordMode = mode
        }
        if let ids = UserDefaults.standard.stringArray(forKey: Self.cameraIDsKey) {
            preferredCameraIDs = ids
        } else if let id = UserDefaults.standard.string(forKey: Self.cameraIDKey), !id.isEmpty {
            preferredCameraIDs = [id]
        }
        updateCameraList()
    }

    private func beginSystemOutputCaptureIfNeeded() {
        guard ampMode == .bass, isRecording, !recordBassOnly else {
            outputTap.stop()
            return
        }
        if outputTap.isRunning { return }
        do {
            try outputTap.start(
                outputUID: CoreAudioDevices.uid(of: outputDeviceID),
                preferGlobalTap: analogDuplexRoute,
                expectedSampleRate: recorder.sampleRate,
                recorder: recorder
            )
        } catch {
            NSLog("xzyqrn amp system tap failed: \(error.localizedDescription)")
            errorMessage = "Recording this amp only. To capture other apps, allow System Audio Recording in System Settings → Privacy & Security."
        }
    }

    private func stopEngineOnly(restoringRoute: (input: AudioDeviceID, output: AudioDeviceID)? = nil) {
        outputTap.stop()
        if isRecording {
            isFinishingRecording = pendingVideoURL != nil
            recorder.stop()
            recorder.videoSink = nil
            isRecording = false
            Task { @MainActor in
                await self.finalizeVideoTake()
                self.isFinishingRecording = false
                self.refreshCameras()
                self.takes = RecordingStore.loadAll()
            }
        }
        stopTakePlayback()
        meterTimer?.invalidate()
        meterTimer = nil
        beatPlayer.playing = false
        if engine.isRunning { engine.stop() }
        if let sinkNode { engine.detach(sinkNode) }
        if let sourceNode { engine.detach(sourceNode) }
        self.sinkNode = nil
        self.sourceNode = nil
        self.renderState = nil
        lastFIFOUnderflowFrames = 0
        lastFIFOOverflowFrames = 0
        analogDuplexRoute = false
        analogAggregateID = 0
        CoreAudioDevices.destroyAnalogAggregate()
        _ = CoreAudioDevices.setDefaultInput(restoringRoute?.input ?? inputDeviceID)
        _ = CoreAudioDevices.setDefaultOutput(restoringRoute?.output ?? outputDeviceID)
        isRunning = false
        liveMetrics.levels = .init()
        liveMetrics.pitch = .init()
        liveMetrics.recording = .init()
        liveMetrics.diagnostics = .init()
    }
}
