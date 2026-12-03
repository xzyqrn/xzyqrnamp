import CoreImage
import Foundation
import Observation

enum VideoSourceID: Hashable, Sendable {
    case screen
    case camera(String)
}

struct VideoLayer: Identifiable, Equatable, Sendable {
    let id: VideoSourceID
    let title: String
    var frame: CGRect
}

@MainActor @Observable
final class VideoPreviewFeed {
    var image: CGImage?
    var liveSources: Set<VideoSourceID> = []
}

enum VideoComposition {
    static let size = CGSize(width: 1920, height: 1080)
    static let bounds = CGRect(origin: .zero, size: size)
    static let fullFrame = CGRect(x: 0, y: 0, width: 1, height: 1)

    static func layout(cameras: [CameraInfo], showsScreen: Bool, frames: [VideoSourceID: CGRect]) -> [VideoLayer] {
        var layers: [VideoLayer] = []
        if showsScreen {
            layers.append(VideoLayer(id: .screen, title: "Screen", frame: fullFrame))
        }
        let insetCount = max(0, cameras.count - (showsScreen ? 0 : 1))
        let columns = max(1, (insetCount + 2) / 3)
        let insetSize = min(0.28, 0.86 / CGFloat(columns))
        let columnGap = min(0.025, 0.08 / CGFloat(columns))
        for (index, camera) in cameras.enumerated() {
            let id = VideoSourceID.camera(camera.id)
            let inset = showsScreen ? index : index - 1
            let frame: CGRect
            if inset < 0 {
                frame = fullFrame
            } else {
                frame = CGRect(
                    x: 0.97 - insetSize - CGFloat(inset / 3) * (insetSize + columnGap),
                    y: 0.97 - insetSize - CGFloat(inset % 3) * (insetSize + 0.025),
                    width: insetSize, height: insetSize
                )
            }
            layers.append(VideoLayer(id: id, title: camera.name, frame: frames[id] ?? frame))
        }
        return layers
    }

    static func cameraFrame(_ frame: CGRect) -> CGRect {
        let width = min(max(frame.width, 0.12), 1)
        return CGRect(x: min(max(frame.minX, 0), 1 - width),
                      y: min(max(frame.minY, 0), 1 - width), width: width, height: width)
    }

    static func image(layers: [VideoLayer], frames: [VideoSourceID: CVPixelBuffer]) -> CIImage {
        var composite = CIImage(color: .black).cropped(to: bounds)
        for layer in layers {
            guard let buffer = frames[layer.id] else { continue }
            let source = CIImage(cvPixelBuffer: buffer)
            let tile = CGRect(x: layer.frame.minX * size.width, y: (1 - layer.frame.maxY) * size.height,
                              width: layer.frame.width * size.width, height: layer.frame.height * size.height)
            let scaleX = tile.width / source.extent.width
            let scaleY = tile.height / source.extent.height
            let scale = layer.id == .screen ? min(scaleX, scaleY) : max(scaleX, scaleY)
            let scaled = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let positioned = scaled.transformed(by: CGAffineTransform(
                translationX: tile.midX - scaled.extent.midX, y: tile.midY - scaled.extent.midY
            ))
            composite = positioned.cropped(to: tile).composited(over: composite)
        }
        return composite
    }
}
