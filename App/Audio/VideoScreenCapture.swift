import Foundation
import ScreenCaptureKit

@MainActor
final class VideoScreenCapture: NSObject, SCContentSharingPickerObserver, SCStreamDelegate {
    private let recorder: VideoRecorder
    private let onChange: (Bool) -> Void
    private let onError: (String) -> Void
    private var stream: SCStream?
    private var isPicking = false
    private var isUpdating = false
    private let picker = SCContentSharingPicker.shared

    init(recorder: VideoRecorder, onChange: @escaping (Bool) -> Void, onError: @escaping (String) -> Void) {
        self.recorder = recorder
        self.onChange = onChange
        self.onError = onError
        super.init()
        picker.add(self)
    }

    func choose() {
        guard !isPicking, !isUpdating else { return }
        var configuration = SCContentSharingPickerConfiguration()
        configuration.allowedPickerModes = [.singleDisplay, .singleWindow]
        picker.defaultConfiguration = configuration
        picker.maximumStreamCount = 1
        picker.isActive = true
        isPicking = true
        if let stream {
            picker.present(for: stream)
        } else {
            picker.present()
        }
    }

    func stop() {
        isPicking = false
        isUpdating = false
        picker.isActive = false
        guard let stream else { return }
        self.stream = nil
        recorder.detachScreen()
        onChange(false)
        Task { try? await stream.stopCapture() }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor in
            self.isPicking = false
            if self.stream == nil { self.picker.isActive = false }
        }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter,
                                          for stream: SCStream?) {
        Task { @MainActor in await self.apply(filter, to: stream) }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        Task { @MainActor in
            guard self.isPicking else { return }
            self.isPicking = false
            if self.stream == nil { self.picker.isActive = false }
            self.onError(error.localizedDescription)
        }
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in
            guard self.stream === stream else { return }
            self.stop()
        }
    }

    private func apply(_ filter: SCContentFilter, to existing: SCStream?) async {
        guard !isUpdating else { return }
        if let existing {
            guard stream === existing else { return }
        } else {
            guard isPicking, stream == nil else { return }
        }
        isPicking = false
        isUpdating = true
        let configuration = Self.configuration(for: filter)
        let capture = existing ?? SCStream(filter: filter, configuration: configuration, delegate: self)
        stream = capture
        defer { if stream === capture { isUpdating = false } }
        do {
            if let existing {
                try await existing.updateContentFilter(filter)
                guard stream === capture else { return }
                try await existing.updateConfiguration(configuration)
            } else {
                try recorder.attachScreen(capture)
                onChange(true)
                try await capture.startCapture()
                if stream !== capture { try? await capture.stopCapture() }
            }
        } catch {
            guard stream === capture else { return }
            stop()
            onError(error.localizedDescription)
        }
    }

    private static func configuration(for filter: SCContentFilter) -> SCStreamConfiguration {
        let naturalWidth = max(2, filter.contentRect.width * CGFloat(filter.pointPixelScale))
        let naturalHeight = max(2, filter.contentRect.height * CGFloat(filter.pointPixelScale))
        let scale = min(1, VideoComposition.size.width / naturalWidth, VideoComposition.size.height / naturalHeight)
        let configuration = SCStreamConfiguration()
        configuration.width = max(2, Int(naturalWidth * scale) & ~1)
        configuration.height = max(2, Int(naturalHeight * scale) & ~1)
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.preservesAspectRatio = true
        configuration.capturesAudio = false
        return configuration
    }
}
