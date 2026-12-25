import CompanionFormat
import CoreGraphics
import Foundation

/// Turns linear radiance into something a screen can show. Display only: the
/// stored values are never changed.
enum RadianceRenderer {
    /// Each lookup covers 8,192 consecutive positive Float encodings, so the
    /// intervals grow with exposure. Only use the table if every input in the
    /// interval has the same display byte. Keep the scalar path at transitions.
    private enum ToneCurve {
        static let shift = 13
        static let first = Int(Float(0x1p-20).bitPattern >> shift)
        static let last = Int(Float(0x1p12).bitPattern >> shift)
        static let table: [UInt16] = (first..<last).map { key in
            let low = Float(bitPattern: UInt32(key) << shift)
            let high = Float(bitPattern: (UInt32(key + 1) << shift) - 1)
            // Bound numerator and denominator separately, including Float rounding
            // in the addition. Leave a margin around half-byte gamma thresholds.
            let lower = (gamma(low / (high + 1)) - 0.001).rounded()
            let upper = (gamma(high / (low + 1)) + 0.001).rounded()
            return lower == upper ? UInt16(lower) : UInt16.max
        }

        private static func gamma(_ value: Float) -> Float {
            pow(max(0, value), 1 / 2.2) * 255
        }

        @inline(__always) static func byte(_ value: Float, table: [UInt16]) -> UInt8 {
            let index = Int(value.bitPattern >> shift) - first
            if table.indices.contains(index) {
                let result = table[index]
                if result != .max { return UInt8(truncatingIfNeeded: result) }
            }
            return UInt8(max(0, min(255, gamma(value / (value + 1)).rounded())))
        }
    }

    /// 8-bit sRGB-like RGBA, row-major from the top. `value × 2^EV` is tone mapped
    /// with x ÷ (1 + x). Flagged pixels are magenta (clipped), blue (black) or grey.
    static func bytes(_ radiance: RadianceImage, exposureEV: Double, showFlags: Bool) -> [UInt8] {
        Array(render(radiance, exposureEV: exposureEV, showFlags: showFlags, check: {}))
    }

    /// Every image is one immutable exposure request. Stop obsolete slider
    /// renders before allocating the output, between tiles and before upload.
    @concurrent static func reviewImage(_ radiance: RadianceImage, exposureEV: Double, showFlags: Bool) async throws -> CGImage? {
        let result = try render(radiance, exposureEV: exposureEV, showFlags: showFlags, check: Task.checkCancellation)
        try Task.checkCancellation()
        return cgImage(result, width: radiance.width, height: radiance.height, alpha: .noneSkipLast)
    }

    private static func render(_ radiance: RadianceImage, exposureEV: Double, showFlags: Bool,
                               check: () throws -> Void) rethrows -> Data {
        try check()
        let gain = Float(pow(2, exposureEV))
        let count = radiance.width * radiance.height
        // Avoid table initialization for thumbnails and fill the provider's Data
        // directly, without holding a second full-size RGBA array during upload.
        let table = count >= 65_536 ? ToneCurve.table : []
        try check()
        var result = Data(repeating: 255, count: count * 4)
        try result.withUnsafeMutableBytes { (out: UnsafeMutableRawBufferPointer) in
            for start in stride(from: 0, to: count, by: 4096) {
                try check()
                for i in start..<min(count, start + 4096) {
                    let offset = i * 4
                    let flag = radiance.pixels[offset + 3]
                    if flag == RadianceImage.Flag.clipped {
                        if showFlags { out[offset + 1] = 0 }
                    } else if flag == RadianceImage.Flag.black {
                        out[offset] = 0
                        out[offset + 1] = 0
                        out[offset + 2] = showFlags ? 153 : 0
                    } else if flag != RadianceImage.Flag.valid {
                        for c in 0..<3 { out[offset + c] = 64 }
                    } else {
                        for c in 0..<3 {
                            out[offset + c] = ToneCurve.byte(radiance.pixels[offset + c] * gain, table: table)
                        }
                    }
                }
            }
        }
        return result
    }

    static func image(_ radiance: RadianceImage, exposureEV: Double, showFlags: Bool) -> CGImage? {
        cgImage(render(radiance, exposureEV: exposureEV, showFlags: showFlags, check: {}), width: radiance.width,
                height: radiance.height, alpha: .noneSkipLast)
    }

    /// Transparent except where a pixel is clipped (red) or black (blue).
    static func flagOverlay(_ radiance: RadianceImage) -> CGImage? {
        var out = [UInt8](repeating: 0, count: radiance.width * radiance.height * 4)
        for i in 0..<(radiance.width * radiance.height) {
            let flag = radiance.pixels[i * 4 + 3]
            if flag == RadianceImage.Flag.clipped { out[i * 4] = 255; out[i * 4 + 3] = 255 }
            else if flag == RadianceImage.Flag.black { out[i * 4 + 2] = 255; out[i * 4 + 3] = 255 }
        }
        return cgImage(out, width: radiance.width, height: radiance.height, alpha: .premultipliedLast)
    }

    static func fraction(_ radiance: RadianceImage, flag: Float) -> Double {
        let count = stride(from: 3, to: radiance.pixels.count, by: 4).reduce(0) { $0 + (radiance.pixels[$1] == flag ? 1 : 0) }
        return Double(count) / Double(radiance.width * radiance.height)
    }

    /// Mean of the valid pixels in a square around a point, for the gray card and base colour samples.
    static func mean(_ radiance: RadianceImage, x: Int, y: Int, radius: Int) -> SIMD3<Float>? {
        var sum = SIMD3<Float>.zero, count = 0
        for py in max(0, y - radius)...min(radiance.height - 1, y + radius) {
            for px in max(0, x - radius)...min(radiance.width - 1, x + radius)
            where radiance.flag(px, py) == RadianceImage.Flag.valid {
                sum += radiance.rgb(px, py)
                count += 1
            }
        }
        return count > 0 ? sum / Float(count) : nil
    }

    static func cgImage(_ bytes: [UInt8], width: Int, height: Int, alpha: CGImageAlphaInfo) -> CGImage? {
        cgImage(Data(bytes), width: width, height: height, alpha: alpha)
    }

    private static func cgImage(_ bytes: Data, width: Int, height: Int, alpha: CGImageAlphaInfo) -> CGImage? {
        guard bytes.count == width * height * 4, let provider = CGDataProvider(data: bytes as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: space, bitmapInfo: CGBitmapInfo(rawValue: alpha.rawValue), provider: provider,
                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
