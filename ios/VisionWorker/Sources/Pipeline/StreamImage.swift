import Foundation
import CoreGraphics
import ImageIO

/// Called only on the ImageIO utility queue; crops live for one serial job.
enum StreamImage {
    static func crop(_ image: RGBImage, detection: ObjectDetection) throws -> (Data, DetectionBox) {
        let box = detection.bboxNorm
        let x = max(0, min(image.width - 1, Int(floor(box.x * Double(image.width)))))
        let y = max(0, min(image.height - 1, Int(floor(box.y * Double(image.height)))))
        let right = max(x + 1, min(image.width, Int(ceil((box.x + box.width) * Double(image.width)))))
        let bottom = max(y + 1, min(image.height, Int(ceil((box.y + box.height) * Double(image.height)))))
        let w = right - x, h = bottom - y
        var bytes = Data(capacity: w * h * 3)
        for row in y..<bottom { bytes.append(contentsOf: image.pixels[((row * image.width + x) * 3)..<((row * image.width + right) * 3)]) }
        guard let provider = CGDataProvider(data: bytes as CFData),
              let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 24, bytesPerRow: w * 3,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: 0), provider: provider,
                decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { throw PipelineError.invalidImage }
        let encoded = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(encoded as CFMutableData, "public.png" as CFString, 1, nil) else { throw PipelineError.invalidImage }
        CGImageDestinationAddImage(destination, cg, nil)
        guard CGImageDestinationFinalize(destination) else { throw PipelineError.invalidImage }
        return (encoded as Data, DetectionBox(x: Double(x) / Double(image.width), y: Double(y) / Double(image.height),
            width: Double(w) / Double(image.width), height: Double(h) / Double(image.height)))
    }
    static func remap(_ detections: [ObjectDetection], crop: DetectionBox, metadata: ImageMetadata) -> [ObjectDetection] {
        let w = Double(metadata.orientation >= 5 ? metadata.height : metadata.width)
        let h = Double(metadata.orientation >= 5 ? metadata.width : metadata.height)
        return detections.map {
            let box = DetectionBox(x: crop.x + $0.bboxNorm.x * crop.width, y: crop.y + $0.bboxNorm.y * crop.height,
                width: $0.bboxNorm.width * crop.width, height: $0.bboxNorm.height * crop.height)
            return ObjectDetection(label: $0.label, classID: $0.classID, confidence: $0.confidence, bboxNorm: box,
                bboxPx: DetectionBox(x: box.x * w, y: box.y * h, width: box.width * w, height: box.height * h))
        }
    }
}
