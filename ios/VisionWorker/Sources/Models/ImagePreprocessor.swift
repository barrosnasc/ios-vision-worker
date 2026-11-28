import Foundation
import CoreGraphics
import ImageIO

struct RGBImage: Sendable {
    let width: Int
    let height: Int
    let pixels: [UInt8]
}

/// RGB, EXIF transpose, JPEG draft for WD14, white square padding, separable
/// antialiased Lanczos-3. Each 8-bit pass uses Pillow's 22-bit coefficient rounding.
/// Decoder differences (ImageIO/libjpeg) are checked separately by parity fixtures.
enum ImagePreprocessor {
    static func decode(_ data: Data, metadata: ImageMetadata, draftSize: Int?) throws -> RGBImage {
        guard metadata.width <= 40_000_000 / metadata.height else {
            throw InferenceError(code: "image_too_large", message: "Inferência limitada a 40 megapixels.")
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { throw PipelineError.invalidImage }
        var options: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
        if let target = draftSize, metadata.format == "public.jpeg" {
            let ratio = min(metadata.width / target, metadata.height / target)
            if let factor = [8, 4, 2].first(where: { $0 <= ratio }) { options[kCGImageSourceSubsampleFactor] = factor }
        }
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary) else { throw PipelineError.invalidImage }
        let w = image.width, h = image.height
        var rgb = [UInt8](repeating: 0, count: w * h * 3)
        // Preserve encoded RGB samples, including colors under transparent alpha.
        if image.bitsPerComponent == 8, image.colorSpace?.model == .rgb,
           [24, 32].contains(image.bitsPerPixel), image.bitmapInfo.intersection(.byteOrderMask) != .byteOrder32Little,
           let provider = image.dataProvider?.data, let bytes = CFDataGetBytePtr(provider) {
            let stride = image.bitsPerPixel / 8
            let alpha = image.alphaInfo
            let first = [.first, .premultipliedFirst, .noneSkipFirst].contains(alpha)
            let offset = first ? 1 : 0
            for y in 0..<h { for x in 0..<w {
                let index = y * image.bytesPerRow + x * stride
                let a = stride == 4 ? bytes[index + (first ? 0 : 3)] : 255
                for c in 0..<3 {
                    let value = bytes[index + offset + c]
                    if alpha == .premultipliedFirst || alpha == .premultipliedLast {
                        rgb[(y * w + x) * 3 + c] = a > 0 ? UInt8(min(255, (Int(value) * 255 + Int(a) / 2) / Int(a))) : 0
                    } else { rgb[(y * w + x) * 3 + c] = value }
                }
            }}
        } else {
            var rgba = [UInt8](repeating: 0, count: w * h * 4)
            let success = rgba.withUnsafeMutableBytes { storage -> Bool in
                guard let context = CGContext(data: storage.baseAddress, width: w, height: h, bitsPerComponent: 8,
                    bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
                context.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h)))
                return true
            }
            guard success else { throw PipelineError.invalidImage }
            for i in 0..<(w * h) { for c in 0..<3 { rgb[i * 3 + c] = rgba[i * 4 + c] } }
        }
        return orient(RGBImage(width: w, height: h, pixels: rgb), orientation: metadata.orientation)
    }

    static func orient(_ image: RGBImage, orientation: Int) -> RGBImage {
        guard (2...8).contains(orientation) else { return image }
        let swap = orientation >= 5
        let w = swap ? image.height : image.width, h = swap ? image.width : image.height
        var pixels = [UInt8](repeating: 0, count: w * h * 3)
        for y in 0..<h { for x in 0..<w {
            let sx: Int, sy: Int
            switch orientation {
            case 2: (sx, sy) = (image.width - 1 - x, y)
            case 3: (sx, sy) = (image.width - 1 - x, image.height - 1 - y)
            case 4: (sx, sy) = (x, image.height - 1 - y)
            case 5: (sx, sy) = (y, x)
            case 6: (sx, sy) = (y, image.height - 1 - x)
            case 7: (sx, sy) = (image.width - 1 - y, image.height - 1 - x)
            default: (sx, sy) = (image.width - 1 - y, x)
            }
            for c in 0..<3 { pixels[(y * w + x) * 3 + c] = image.pixels[(sy * image.width + sx) * 3 + c] }
        }}
        return RGBImage(width: w, height: h, pixels: pixels)
    }

    static func tensor(_ image: RGBImage, role: String, size: Int) -> [Float] {
        let tagger = role == "danbooru"
        var source = image
        if tagger {
            let side = max(image.width, image.height), left = (side - image.width) / 2, top = (side - image.height) / 2
            var pixels = [UInt8](repeating: 255, count: side * side * 3)
            for y in 0..<image.height {
                let start = ((y + top) * side + left) * 3
                pixels.replaceSubrange(start..<(start + image.width * 3), with: image.pixels[(y * image.width * 3)..<((y + 1) * image.width * 3)])
            }
            source = RGBImage(width: side, height: side, pixels: pixels)
        }
        let pixels = resize(source, width: size, height: size).pixels
        var tensor = [Float](repeating: 0, count: size * size * 3)
        let mean: [Float] = role == "dino" ? [0.485, 0.456, 0.406] : (role == "ccip" ? [0.48145466, 0.4578275, 0.40821073] : [0.5, 0.5, 0.5])
        let std: [Float] = role == "dino" ? [0.229, 0.224, 0.225] : (role == "ccip" ? [0.26862954, 0.26130258, 0.27577711] : [0.5, 0.5, 0.5])
        for i in 0..<(size * size) { for c in 0..<3 {
            if tagger { tensor[i * 3 + c] = Float(pixels[i * 3 + 2 - c]) }
            else { tensor[c * size * size + i] = (Float(pixels[i * 3 + c]) / 255 - mean[c]) / std[c] }
        }}
        return tensor
    }

    private static func coefficients(input: Int, output: Int) -> [(Int, [Int64])] {
        let scale = Double(input) / Double(output), filterScale = max(1, scale), support = 3 * filterScale
        func sinc(_ x: Double) -> Double { x == 0 ? 1 : sin(x * .pi) / (x * .pi) }
        return (0..<output).map { position in
            let center = (Double(position) + 0.5) * scale
            let lower = max(0, Int(center - support + 0.5)), upper = min(input, Int(center + support + 0.5))
            var weights = (lower..<upper).map { index -> Double in
                let x = (Double(index) - center + 0.5) / filterScale
                return abs(x) < 3 ? sinc(x) * sinc(x / 3) : 0
            }
            let sum = weights.reduce(0, +)
            if sum != 0 { weights = weights.map { $0 / sum } }
            return (lower, weights.map { Int64(($0 * Double(1 << 22)).rounded(.toNearestOrAwayFromZero)) })
        }
    }

    static func resize(_ image: RGBImage, width: Int, height: Int) -> RGBImage {
        var intermediate = image
        if image.width != width {
            let weights = coefficients(input: image.width, output: width)
            var pixels = [UInt8](repeating: 0, count: width * image.height * 3)
            for y in 0..<image.height { for x in 0..<width { for c in 0..<3 {
                let (start, values) = weights[x]
                var sum: Int64 = 1 << 21
                for (i, weight) in values.enumerated() { sum += Int64(image.pixels[(y * image.width + start + i) * 3 + c]) * weight }
                pixels[(y * width + x) * 3 + c] = UInt8(clamping: sum >> 22)
            }}}
            intermediate = RGBImage(width: width, height: image.height, pixels: pixels)
        }
        guard intermediate.height != height else { return intermediate }
        let weights = coefficients(input: intermediate.height, output: height)
        var pixels = [UInt8](repeating: 0, count: width * height * 3)
        for y in 0..<height { for x in 0..<width { for c in 0..<3 {
            let (start, values) = weights[y]
            var sum: Int64 = 1 << 21
            for (i, weight) in values.enumerated() { sum += Int64(intermediate.pixels[((start + i) * width + x) * 3 + c]) * weight }
            pixels[(y * width + x) * 3 + c] = UInt8(clamping: sum >> 22)
        }}}
        return RGBImage(width: width, height: height, pixels: pixels)
    }
}
