import CompanionFormat
import CoreGraphics
import Foundation

/// Turns linear radiance into something a screen can show. Display only: the
/// stored values are never changed.
enum RadianceRenderer {
    /// 8-bit sRGB-like RGBA, row-major from the top. `value × 2^EV` is tone mapped
    /// with x ÷ (1 + x). Flagged pixels are magenta (clipped), blue (black) or grey.
    static func bytes(_ radiance: RadianceImage, exposureEV: Double, showFlags: Bool) -> [UInt8] {
        let gain = Float(pow(2, exposureEV))
        var out = [UInt8](repeating: 255, count: radiance.width * radiance.height * 4)
        for i in 0..<(radiance.width * radiance.height) {
            let flag = radiance.pixels[i * 4 + 3]
            var rgb = SIMD3(radiance.pixels[i * 4], radiance.pixels[i * 4 + 1], radiance.pixels[i * 4 + 2]) * gain
            rgb = rgb / (rgb + 1)
            var display = SIMD3(pow(max(0, rgb.x), 1 / 2.2), pow(max(0, rgb.y), 1 / 2.2), pow(max(0, rgb.z), 1 / 2.2))
            if flag == RadianceImage.Flag.clipped { display = showFlags ? SIMD3(1, 0, 1) : SIMD3(repeating: 1) }
            else if flag == RadianceImage.Flag.black { display = showFlags ? SIMD3(0, 0, 0.6) : .zero }
            else if flag != RadianceImage.Flag.valid { display = SIMD3(repeating: 0.25) }
            for c in 0..<3 { out[i * 4 + c] = UInt8(max(0, min(255, (display[c] * 255).rounded()))) }
        }
        return out
    }

    static func image(_ radiance: RadianceImage, exposureEV: Double, showFlags: Bool) -> CGImage? {
        cgImage(bytes(radiance, exposureEV: exposureEV, showFlags: showFlags), width: radiance.width,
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
        guard bytes.count == width * height * 4, let provider = CGDataProvider(data: Data(bytes) as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: space, bitmapInfo: CGBitmapInfo(rawValue: alpha.rawValue), provider: provider,
                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
