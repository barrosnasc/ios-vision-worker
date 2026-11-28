import Foundation
import CoreGraphics

/// Synchronous C ABI adapter, called only from the thumbnail utility queue.
/// The output is copied into Swift Data before Rust releases its allocation.
enum RustJXLEncoder {
    static func encode(_ image: CGImage, quality: Double, cancellation: PipelineCancellation? = nil) throws -> Data {
        try cancellation?.check()
        try ThumbnailOptions(maxSize: max(image.width, image.height), quality: quality).validate()
        let w = image.width, h = image.height
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let converted = rgba.withUnsafeMutableBytes { bytes -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: bytes.baseAddress, width: w, height: h,
                    bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                    bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: w, height: h))
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        try cancellation?.check()
        guard converted else { throw failure() }
        // noneSkipLast is RGBX, not RGBA. Pass packed RGB, never interpret the
        // unused byte as alpha or assume the CGImage provider's byte order/stride.
        var rgb = [UInt8](repeating: 0, count: w * h * 3)
        for row in 0..<h {
            try cancellation?.check()
            for pixel in (row * w)..<((row + 1) * w) {
                for channel in 0..<3 { rgb[pixel * 3 + channel] = rgba[pixel * 4 + channel] }
            }
        }
        try cancellation?.check()
        var output = VWJXLBuffer(data: nil, len: 0)
        defer { vw_jxl_free(&output) }
        let status = rgb.withUnsafeBufferPointer {
            vw_jxl_encode($0.baseAddress, $0.count, UInt32(w), UInt32(h), 3, Float(quality), &output)
        }
        // libjxl itself is synchronous. Its buffer is freed even when this
        // check discards a completed encode, before copying/serializing bytes.
        try cancellation?.check()
        guard status == 0, let pointer = output.data, output.len > 0 else { throw failure() }
        let bytes = Data(bytes: pointer, count: output.len)
        guard JXLThumbnailRenderer.hasJXLSignature(bytes) else { throw failure() }
        return bytes
    }

    private static func failure() -> InferenceError {
        InferenceError(code: "jxl_encoding_failed", message: "Falha no encoder JPEG XL Rust embutido.")
    }
}
