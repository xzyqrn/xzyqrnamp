import AppKit
import AVKit
import SwiftUI

struct RecordModePicker: View {
    @Binding var selection: RecordMode
    var enabled: Bool = true

    var body: some View {
        HStack(spacing: 0) {
            modeTab(.audio, title: "Audio", icon: "waveform")
            modeTab(.video, title: "Video", icon: "video")
        }
        .background(AmpTheme.inset)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(AmpTheme.line, lineWidth: 1)
                .allowsHitTesting(false)
        )
        .opacity(enabled ? 1 : 0.45)
        .disabled(!enabled)
        .help("Audio writes a WAV take. Video includes your selected cameras and screen with the amp audio.")
    }

    private func modeTab(_ mode: RecordMode, title: String, icon: String) -> some View {
        Button {
            selection = mode
        } label: {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 9, weight: .bold))
                Text(title.uppercased())
                    .font(AmpTheme.label(9))
                    .tracking(1.0)
            }
            .foregroundStyle(selection == mode ? AmpTheme.bg : AmpTheme.muted)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(selection == mode ? AmpTheme.accent : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(2)
    }
}

struct VideoSourceMenu: View {
    @EnvironmentObject private var session: AmpSession
    var allowsScreenSharing = true

    var body: some View {
        Menu {
            if session.cameras.isEmpty {
                Text("No cameras detected")
            }
            ForEach(session.cameras) { camera in
                Button {
                    session.toggleCamera(camera.id)
                } label: {
                    if session.selectedCameraIDs.contains(camera.id) {
                        Label(camera.name, systemImage: "checkmark")
                    } else {
                        Text(camera.name)
                    }
                }
            }
            if allowsScreenSharing {
                Divider()
                Button(session.isSharingScreen ? "Change screen or window…" : "Share screen or window…") {
                    session.chooseScreen()
                }
                if session.isSharingScreen {
                    Button("Stop sharing screen") { session.stopScreenSharing() }
                }
            }
            Divider()
            Button("Refresh cameras", action: session.refreshCameras)
            Link("Set up iPhone camera…", destination: URL(string: "https://support.apple.com/en-us/102546")!)
        } label: {
            Label(allowsScreenSharing ? "Sources" : "Cameras", systemImage: allowsScreenSharing ? "video" : "camera")
        }
        .fixedSize()
        .help("Select the cameras to include in video takes")
    }
}

struct VideoPreviewHost: View {
    @EnvironmentObject private var session: AmpSession
    var placementID: String
    var bottomReserve: CGFloat

    var body: some View {
        if session.recordMode == .video {
            FloatingVideoPreview(placementID: placementID, bottomReserve: bottomReserve)
        }
    }
}

private struct FloatingVideoPreview: View {
    @EnvironmentObject private var session: AmpSession
    let placementID: String
    let bottomReserve: CGFloat
    @State private var offset = CGSize.zero
    @State private var moveStart: CGSize?
    @State private var resizeStart: CGFloat?
    @State private var width: CGFloat = 300

    var body: some View {
        GeometryReader { geometry in
            let maxWidth = max(220, min(720, geometry.size.width - 32, (geometry.size.height - 64) * 16 / 9))
            let previewWidth = min(width, maxWidth)
            let height = previewWidth * 9 / 16 + 48
            let dock = CGPoint(x: geometry.size.width - previewWidth - 16,
                               y: geometry.size.height - height - bottomReserve)
            let limit = CGPoint(x: geometry.size.width - previewWidth - 8, y: geometry.size.height - height - 8)
            let origin = CGPoint(
                x: min(max(8, dock.x + offset.width), limit.x),
                y: min(max(8, dock.y + offset.height), limit.y)
            )
            VStack(spacing: 0) {
                header
                    .contentShape(Rectangle())
                    .gesture(moveGesture(origin: origin, dock: dock, limit: limit))
                scene
                    .frame(width: previewWidth, height: previewWidth * 9 / 16)
                footer(maxWidth: maxWidth)
            }
            .frame(width: previewWidth)
            .background(AmpTheme.surfaceRaised)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8).strokeBorder(AmpTheme.lineStrong).allowsHitTesting(false)
            }
            .shadow(color: .black.opacity(0.5), radius: 10, y: 4)
            .position(x: origin.x + previewWidth / 2, y: origin.y + height / 2)
        }
        .onAppear {
            let defaults = UserDefaults.standard
            offset = CGSize(width: defaults.double(forKey: defaultsKey + ".w"),
                            height: defaults.double(forKey: defaultsKey + ".h"))
            if let storedWidth = defaults.object(forKey: defaultsKey + ".width") as? Double {
                width = max(220, storedWidth)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(AmpTheme.faint)
                .accessibilityHidden(true)
            Text(session.isRecording ? "REC" : "Video preview")
                .foregroundStyle(session.isRecording ? AmpTheme.danger : AmpTheme.text)
            Spacer(minLength: 4)
            if session.videoLayers.contains(where: { $0.id != .screen }) {
                Button(action: session.resetVideoLayout) {
                    Image(systemName: "arrow.counterclockwise")
                }
                .buttonStyle(.plain)
                .foregroundStyle(AmpTheme.muted)
                .accessibilityLabel("Reset camera layout")
                .help("Reset camera layout")
            }
        }
        .font(AmpTheme.label(10))
        .padding(.horizontal, 8)
        .frame(height: 28)
        .help("Drag to move the preview")
    }

    private var scene: some View {
        GeometryReader { geometry in
            ZStack(alignment: .topLeading) {
                Color.black
                VideoSceneImage(feed: session.videoRecorder.preview)
                if session.videoLayers.isEmpty {
                    Text("Choose cameras or share a screen in Sources")
                        .font(AmpTheme.caption(11))
                        .foregroundStyle(AmpTheme.muted)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(8)
                }
                ForEach(session.videoLayers) { layer in
                    VideoTileOverlay(layer: layer, canvas: geometry.size, feed: session.videoRecorder.preview) { frame in
                        session.setCameraFrame(frame, for: layer.id)
                    }
                    .frame(width: layer.frame.width * geometry.size.width,
                           height: layer.frame.height * geometry.size.height)
                    .position(x: layer.frame.midX * geometry.size.width,
                              y: layer.frame.midY * geometry.size.height)
                }
            }
        }
        .clipped()
    }

    private func footer(maxWidth: CGFloat) -> some View {
        HStack {
            Image(systemName: "arrow.up.right.and.arrow.down.left")
                .padding(.horizontal, 8)
                .frame(height: 20)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        if resizeStart == nil { resizeStart = min(width, maxWidth) }
                        width = min(maxWidth, max(220, (resizeStart ?? width) - value.translation.width))
                    }
                    .onEnded { _ in
                        resizeStart = nil
                        saveWidth()
                    })
                .accessibilityLabel("Resize preview")
                .accessibilityAdjustableAction { direction in
                    width = min(maxWidth, max(220, min(width, maxWidth) + (direction == .increment ? 40 : -40)))
                    saveWidth()
                }
                .help("Drag the corner left or right to resize the preview")
            Spacer(minLength: 0)
            if let message = session.videoSourceMessage {
                Text(message)
                    .lineLimit(1)
                    .help(message)
                    .foregroundStyle(AmpTheme.warn)
                    .padding(.trailing, 8)
            }
        }
        .font(AmpTheme.caption(10))
        .foregroundStyle(AmpTheme.muted)
        .frame(height: 20)
    }

    private func moveGesture(origin: CGPoint, dock: CGPoint, limit: CGPoint) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { value in
                if moveStart == nil { moveStart = CGSize(width: origin.x, height: origin.y) }
                guard let start = moveStart else { return }
                offset = CGSize(width: min(max(8, start.width + value.translation.width), limit.x) - dock.x,
                                height: min(max(8, start.height + value.translation.height), limit.y) - dock.y)
            }
            .onEnded { _ in
                moveStart = nil
                UserDefaults.standard.set(Double(offset.width), forKey: defaultsKey + ".w")
                UserDefaults.standard.set(Double(offset.height), forKey: defaultsKey + ".h")
            }
    }

    private var defaultsKey: String { "xzyqrn.cameraPreviewOffset.\(placementID)" }

    private func saveWidth() {
        UserDefaults.standard.set(Double(width), forKey: defaultsKey + ".width")
    }
}

private struct VideoSceneImage: View {
    let feed: VideoPreviewFeed

    var body: some View {
        if let image = feed.image {
            Image(decorative: image, scale: 1)
                .resizable()
                .allowsHitTesting(false)
        }
    }
}

private struct VideoTileOverlay: View {
    let layer: VideoLayer
    let canvas: CGSize
    let feed: VideoPreviewFeed
    let update: (CGRect) -> Void
    @State private var startFrame: CGRect?

    var body: some View {
        let live = feed.liveSources.contains(layer.id)
        ZStack {
            if !live {
                Text("Waiting for \(layer.title)")
                    .font(AmpTheme.caption(10))
                    .foregroundStyle(AmpTheme.muted)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .padding(5)
                    .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 4))
            }
            if case .camera = layer.id {
                Rectangle()
                    .strokeBorder(AmpTheme.lineStrong)
                    .contentShape(Rectangle())
                    .gesture(tileGesture(resizing: false))
                    .help("Drag to move \(layer.title)")
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if case .camera = layer.id {
                let size = min(21, max(10, canvas.height * layer.frame.height / 2))
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: min(9, size - 3), weight: .semibold))
                    .foregroundStyle(AmpTheme.text)
                    .frame(width: size + 4, height: size)
                    .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 4))
                    .padding(3)
                    .contentShape(Rectangle())
                    .gesture(tileGesture(resizing: true))
                    .accessibilityLabel("Resize \(layer.title)")
                    .accessibilityAdjustableAction { direction in
                        resize(layer.frame, by: direction == .increment ? 0.06 : -0.06)
                    }
                    .help("Drag to resize \(layer.title) in the recording")
            }
        }
    }

    private func tileGesture(resizing: Bool) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { value in
                if startFrame == nil { startFrame = layer.frame }
                guard let startFrame, canvas.width > 0, canvas.height > 0 else { return }
                let dx = value.translation.width / canvas.width
                let dy = value.translation.height / canvas.height
                if resizing {
                    resize(startFrame, by: abs(dx) >= abs(dy) ? dx : dy)
                } else {
                    update(startFrame.offsetBy(dx: dx, dy: dy))
                }
            }
            .onEnded { _ in startFrame = nil }
    }

    private func resize(_ start: CGRect, by amount: CGFloat) {
        let size = min(max(0.12, start.width + amount), 1)
        update(CGRect(origin: start.origin, size: CGSize(width: size, height: size)))
    }
}

@MainActor
final class VideoTakePanelController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private var player: AVPlayer?
    private var endObserver: NSObjectProtocol?
    var onClose: (() -> Void)?

    func show(take: RecordingTake) {
        close()
        let player = AVPlayer(url: take.url)
        self.player = player

        let playerView = AVPlayerView(frame: NSRect(x: 0, y: 0, width: 760, height: 480))
        playerView.player = player
        playerView.controlsStyle = .inline
        playerView.showsFullScreenToggleButton = true
        playerView.videoGravity = .resizeAspect

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 480),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = take.name
        window.contentView = playerView
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 420, height: 280)
        window.appearance = NSAppearance(named: .darkAqua)
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.window = window

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: player.currentItem,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.onClose?()
            }
        }
        player.play()
    }

    func close() {
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        player?.pause()
        player = nil
        window?.delegate = nil
        window?.close()
        window = nil
    }

    func windowWillClose(_ notification: Notification) {
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        player?.pause()
        player = nil
        window = nil
        onClose?()
    }
}
