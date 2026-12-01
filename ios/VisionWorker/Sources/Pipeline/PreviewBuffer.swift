import Foundation
import ImageIO
import CoreGraphics

struct ImagePreview: @unchecked Sendable {
    let image: CGImage
    let detections: [ObjectDetection]
    let modelRole: String?
}

/// No URLs, encoders, or persistence: at most 8 × 256 × 256 × 4 decoded bytes (~2 MiB).
/// Generation invalidation prevents in-flight decoding from repopulating a cleared buffer.
final class PreviewBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var enabled = false
    private var generation: UInt64 = 0
    private var entries: [(String, ImagePreview)] = []
    var count: Int { lock.withLock { entries.count } }
    func configure(enabled: Bool) {
        lock.withLock { self.enabled = enabled; generation &+= 1; if !enabled { entries.removeAll() } }
    }
    func clear() { lock.withLock { generation &+= 1; entries.removeAll() } }
    func preview(for id: String) -> ImagePreview? { lock.withLock { entries.first { $0.0 == id }?.1 } }
    func remove(id: String) { lock.withLock { entries.removeAll { $0.0 == id } } }
    func retain(ids: Set<String>) { lock.withLock { entries.removeAll { !ids.contains($0.0) } } }
    func capture(_ data: Data, id: String, detections: [ObjectDetection] = [], modelRole: String? = nil) {
        guard let token = lock.withLock({ enabled ? generation : nil }) else { return }
        autoreleasepool {
            guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 256,
                    kCGImageSourceShouldCacheImmediately: true
                  ] as CFDictionary),
                  image.width > 0, image.height > 0, image.width <= 256, image.height <= 256,
                  let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                    bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            guard let boundedImage = context.makeImage() else { return }
            lock.withLock {
                guard enabled, generation == token else { return }
                entries.removeAll { $0.0 == id }
                entries.append((id, ImagePreview(image: boundedImage, detections: Array(detections.prefix(300)), modelRole: modelRole)))
                if entries.count > 8 { entries.removeFirst(entries.count - 8) }
            }
        }
    }
}
