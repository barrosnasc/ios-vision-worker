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
    static func decode(_ data: Data, metadata: ImageMetadata, draftSize: Int?, shared: RequestImage? = nil) throws -> RGBImage {
        if metadata.format == "rgb888" {
            guard data.count == 640 * 640 * 3 else { throw PipelineError.invalidImage }
            return RGBImage(width: 640, height: 640, pixels: Array(data))
        }
        guard metadata.width > 0, metadata.height > 0, metadata.width <= 40_000_000 / metadata.height else {
            throw InferenceError(code: "image_too_large", message: "Inferência limitada a 40 megapixels.")
        }
        let image = try (shared ?? RequestImage(data: data, metadata: metadata)).decoded(draftSize: draftSize)
        let w = image.width, h = image.height
        guard w > 0, h > 0, w <= 40_000_000 / h, max(w, h) <= 6_324 else {
            throw InferenceError(code: "image_too_large", message: "Dimensões decodificadas excedem o orçamento de pré-processamento.")
        }
        var rgb = [UInt8](repeating: 0, count: w * h * 3)
        // Read encoded samples without a CGContext color-space conversion.
        // Unsupported pixel representations fail open to the local Python worker.
        let channels = image.bitsPerPixel / 8
        let gray = image.colorSpace?.model == .monochrome
        guard image.bitsPerComponent == 8,
              (gray && [1, 2].contains(channels)) || (image.colorSpace?.model == .rgb && [3, 4].contains(channels)),
              let provider = image.dataProvider?.data, CFDataGetLength(provider) >= image.bytesPerRow * h,
              let bytes = CFDataGetBytePtr(provider) else {
            throw InferenceError(code: "unsupported_pixel_format", message: "Inferência requer RGB/grayscale de 8 bits decodificado; use o backend local para este formato.")
        }
        let alpha = image.alphaInfo
        let first = [CGImageAlphaInfo.first, .premultipliedFirst, .noneSkipFirst].contains(alpha)
        let little = channels == 4 && image.bitmapInfo.intersection(.byteOrderMask) == .byteOrder32Little
        let components = gray ? [first ? 1 : 0, first ? 1 : 0, first ? 1 : 0] :
            (little ? (first ? [2, 1, 0] : [3, 2, 1]) : (first ? [1, 2, 3] : [0, 1, 2]))
        let alphaIndex = little ? (first ? 3 : 0) : (first ? 0 : channels - 1)
        let premultiplied = alpha == .premultipliedFirst || alpha == .premultipliedLast
        for y in 0..<h { for x in 0..<w {
            let index = y * image.bytesPerRow + x * channels
            let a = bytes[index + alphaIndex]
            for c in 0..<3 {
                let value = bytes[index + components[c]]
                rgb[(y * w + x) * 3 + c] = premultiplied ?
                    (a > 0 ? UInt8(min(255, (Int(value) * 255 + Int(a) / 2) / Int(a))) : 0) : value
            }
        }}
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

    private static func coefficients(input: Int, output: Int, bicubic: Bool = false) -> [(Int, [Int64])] {
        let scale = Double(input) / Double(output), filterScale = max(1, scale), support = (bicubic ? 2.0 : 3.0) * filterScale
        func sinc(_ x: Double) -> Double { x == 0 ? 1 : sin(x * .pi) / (x * .pi) }
        return (0..<output).map { position in
            let center = (Double(position) + 0.5) * scale
            let lower = max(0, Int(center - support + 0.5)), upper = min(input, Int(center + support + 0.5))
            var weights = (lower..<upper).map { index -> Double in
                let x = (Double(index) - center + 0.5) / filterScale
                if bicubic {
                    let a = abs(x)
                    if a < 1 { return ((1.5 * a - 2.5) * a) * a + 1 }
                    if a < 2 { return ((-0.5 * a + 2.5) * a - 4) * a + 2 }
                    return 0
                }
                return abs(x) < 3 ? sinc(x) * sinc(x / 3) : 0
            }
            let sum = weights.reduce(0, +)
            if sum != 0 { weights = weights.map { $0 / sum } }
            return (lower, weights.map { Int64(($0 * Double(1 << 22)).rounded(.toNearestOrAwayFromZero)) })
        }
    }

    static func resize(_ image: RGBImage, width: Int, height: Int, bicubic: Bool = false) -> RGBImage {
        var intermediate = image
        if image.width != width {
            let weights = coefficients(input: image.width, output: width, bicubic: bicubic)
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
        let weights = coefficients(input: intermediate.height, output: height, bicubic: bicubic)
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
