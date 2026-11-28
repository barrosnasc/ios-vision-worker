import Foundation
import CoreGraphics
import ImageIO

struct ThumbnailOptions: Codable, Equatable, Sendable {
    var maxSize: Int = 512
    var quality: Double = 0.82

    func validate() throws {
        guard (1...4096).contains(maxSize), quality.isFinite, (0.1...1).contains(quality) else {
            throw InferenceError(code: "invalid_thumbnail_options", message: "thumb_max_size deve estar entre 1 e 4096; thumb_quality entre 0.1 e 1.0.", status: 400)
        }
    }
}

struct ThumbnailResult: Codable, Sendable {
    let dataBase64: String
    let format: String
    let mimeType: String
    let width: Int
    let height: Int
    let byteSize: Int
}

/// Request lifetime only. Immutable CGImages are shared across the serial utility
/// queues; the lock protects lazy decoding and is never acquired on the main thread.
/// Separate JPEG draft profiles preserve the Python tagger's encoded samples.
final class RequestImage: @unchecked Sendable {
    let data: Data
    let metadata: ImageMetadata
    private let lock = NSLock()
    private var images: [Int: CGImage] = [:]
    private var decodes = 0
    var decodeCount: Int { lock.withLock { decodes } }

    init(data: Data, metadata: ImageMetadata) { self.data = data; self.metadata = metadata }

    func decoded(draftSize: Int?) throws -> CGImage {
        try lock.withLock {
            var factor = 1
            if let target = draftSize, metadata.format == "public.jpeg" {
                let ratio = min(metadata.width / target, metadata.height / target)
                factor = [8, 4, 2].first(where: { $0 <= ratio }) ?? 1
            }
            if let image = images[factor] { return image }
            guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { throw PipelineError.invalidImage }
            var options: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
            if factor > 1 { options[kCGImageSourceSubsampleFactor] = factor }
            guard let image = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary),
                  CGImageSourceGetStatus(source) == .statusComplete,
                  CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { throw PipelineError.invalidImage }
            images[factor] = image
            decodes += 1
            return image
        }
    }

    func thumbnail(maxSize: Int) throws -> CGImage {
        // Clamp using ORIGINAL dimensions before ImageIO. Embedded thumbnails
        // are ignored and EXIF is baked into the output's pixels.
        let target = min(maxSize, max(metadata.width, metadata.height))
        if let shared = lock.withLock({ images.values.filter { max($0.width, $0.height) >= target }.max { $0.width * $0.height < $1.width * $1.height } }) {
            return try JXLThumbnailRenderer.srgb(shared, orientation: metadata.orientation, maxSize: target,
                                                 originalWidth: metadata.width, originalHeight: metadata.height)
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: target,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary),
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { throw PipelineError.invalidImage }
        lock.withLock { decodes += 1 }
        return try JXLThumbnailRenderer.srgb(image, orientation: 1, maxSize: target)
    }
}

protocol ThumbnailRendering: Sendable {
    func isAvailable() async -> Bool
    func render(_ image: RequestImage, options: ThumbnailOptions) async throws -> ThumbnailResult
}

/// Native ImageIO only. No JPEG/WebP substitution and no Core ML/cache access.
/// A cached encode/decode probe establishes capability on the running OS/device.
actor JXLThumbnailRenderer: ThumbnailRendering {
    private var available: Bool?
    private let queue = DispatchQueue(label: "br.com.visionworker.thumbnail", qos: .utility)
    static let typeIdentifier = "public.jpeg-xl"

    func isAvailable() async -> Bool {
        if let available { return available }
        let value = await withCheckedContinuation { continuation in
            queue.async {
                let result: Bool = autoreleasepool {
                    guard (CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []).contains(Self.typeIdentifier),
                          let context = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
                    context.setFillColor(red: 0.3, green: 0.6, blue: 0.9, alpha: 1)
                    context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
                    guard let image = context.makeImage(), let bytes = try? Self.encode(image, quality: 0.82),
                          let source = CGImageSourceCreateWithData(bytes as CFData, nil),
                          let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return false }
                    return decoded.width == 8 && decoded.height == 8
                }
                continuation.resume(returning: result)
            }
        }
        available = value
        return value
    }

    func render(_ image: RequestImage, options: ThumbnailOptions) async throws -> ThumbnailResult {
        try options.validate()
        try Task.checkCancellation()
        guard await isAvailable() else {
            throw InferenceError(code: "jxl_encoder_unavailable", message: "Encoder JPEG XL indisponível neste dispositivo; use fail-open local.", status: 501)
        }
        let result: Result<ThumbnailResult, Error> = await withCheckedContinuation { continuation in
            queue.async {
                let result: Result<ThumbnailResult, Error> = autoreleasepool {
                    Result {
                        let thumbnail = try image.thumbnail(maxSize: options.maxSize)
                        let bytes = try Self.encode(thumbnail, quality: options.quality)
                        return ThumbnailResult(dataBase64: bytes.base64EncodedString(), format: "jxl", mimeType: "image/jxl",
                                               width: thumbnail.width, height: thumbnail.height, byteSize: bytes.count)
                    }
                }
                continuation.resume(returning: result)
            }
        }
        try Task.checkCancellation() // synchronous ImageIO must exit before FIFO advances
        do { return try result.get() }
        catch let error as InferenceError {
            if ["jxl_encoder_unavailable", "jxl_encoding_failed"].contains(error.code) { available = false }
            throw error
        }
    }

    nonisolated static func hasJXLSignature(_ data: Data) -> Bool {
        data.starts(with: [0xff, 0x0a]) || data.starts(with: [0, 0, 0, 12, 0x4a, 0x58, 0x4c, 0x20, 13, 10, 0x87, 10])
    }

    nonisolated static func encode(_ image: CGImage, quality: Double) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data as CFMutableData, typeIdentifier as CFString, 1, nil) else {
            throw InferenceError(code: "jxl_encoder_unavailable", message: "ImageIO não oferece destino JPEG XL; use fail-open local.", status: 501)
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination), hasJXLSignature(data as Data) else {
            throw InferenceError(code: "jxl_encoding_failed", message: "ImageIO falhou ao finalizar JPEG XL; use fail-open local.")
        }
        return data as Data
    }

    /// Convert grayscale, CMYK, wide gamut, 16-bit and alpha to opaque 8-bit sRGB.
    /// Composite transparency over white; strip source metadata from the output.
    nonisolated static func srgb(_ image: CGImage, orientation: Int, maxSize: Int,
                                 originalWidth: Int? = nil, originalHeight: Int? = nil) throws -> CGImage {
        let swap = (5...8).contains(orientation)
        let encodedW = originalWidth ?? image.width, encodedH = originalHeight ?? image.height
        let sourceW = swap ? encodedH : encodedW, sourceH = swap ? encodedW : encodedH
        let side = min(maxSize, max(sourceW, sourceH))
        let w = sourceW >= sourceH ? side : max(1, Int((Double(sourceW) * Double(side) / Double(sourceH)).rounded()))
        let h = sourceH >= sourceW ? side : max(1, Int((Double(sourceH) * Double(side) / Double(sourceW)).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw InferenceError(code: "thumbnail_conversion_failed", message: "Não foi possível converter a miniatura para sRGB.")
        }
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let width = CGFloat(w), height = CGFloat(h)
        // EXIF transform in normalized image coordinates (CoreGraphics y-up).
        let transforms: [Int: CGAffineTransform] = [
            2: .init(a: -1, b: 0, c: 0, d: 1, tx: width, ty: 0),
            3: .init(a: -1, b: 0, c: 0, d: -1, tx: width, ty: height),
            4: .init(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: height),
            5: .init(a: 0, b: -1, c: -1, d: 0, tx: width, ty: height),
            6: .init(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: height),
            7: .init(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0),
            8: .init(a: 0, b: 1, c: -1, d: 0, tx: width, ty: 0)
        ]
        context.concatenate(transforms[orientation] ?? .identity)
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: swap ? height : width, height: swap ? width : height))
        guard let result = context.makeImage() else { throw PipelineError.invalidImage }
        return result
    }
}
