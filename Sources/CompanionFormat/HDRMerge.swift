import Foundation

/// Merges exposure brackets of linear sensor values into one relative radiance image.
public enum HDRMerge {
    public struct Bracket: Sendable {
        /// Linear RGB sensor values where 0 is black and 1 is sensor white. The flag channel is ignored.
        public var image: RadianceImage
        /// Relative exposure: seconds × ISO ÷ 100.
        public var exposure: Double
        public init(image: RadianceImage, exposure: Double) { self.image = image; self.exposure = exposure }
        public init(image: RadianceImage, seconds: Double, iso: Float) {
            self.init(image: image, exposure: seconds * Double(iso) / 100)
        }
    }

    public static let defaultBlackLevel: Float = 0.02, defaultWhiteLevel: Float = 0.98

    /// A hat that is 1 at mid-grey and falls to 0 at the black and white levels.
    public static func weight(_ value: Float, black: Float, white: Float) -> Float {
        let middle = (black + white) / 2
        return max(0, min((value - black) / (middle - black), (white - value) / (white - middle)))
    }

    /// Each pixel is the weighted mean of value ÷ exposure over the brackets. The
    /// weight is the hat of the brightest channel times the exposure, so a channel
    /// near clipping never contributes and longer exposures count for more.
    ///
    /// A pixel whose brightest channel is at or above `white` in every bracket is
    /// flagged clipped. One at or below `black` in every bracket is flagged black.
    /// Both get zero RGB: the merge reports that it has no value and invents none.
    public static func merge(_ brackets: [Bracket], black: Float = defaultBlackLevel,
                             white: Float = defaultWhiteLevel) throws -> RadianceImage {
        guard let first = brackets.first, brackets.count <= 16 else {
            throw CaptureError("Merge between 1 and 16 brackets.")
        }
        guard black >= 0, white > black, white <= 1,
              brackets.allSatisfy({ $0.image.width == first.image.width && $0.image.height == first.image.height
                                    && $0.exposure.isFinite && $0.exposure > 0 }) else {
            throw CaptureError("Brackets need the same size, positive exposures and black below white.")
        }
        let width = first.image.width, height = first.image.height
        let exposures = brackets.map { Float($0.exposure) }
        var result = try RadianceImage(width: width, height: height)
        for i in 0..<(width * height) {
            var sum = SIMD3<Float>.zero, total: Float = 0
            var clipped = 0, dark = 0
            // The longest bracket that is not clipped, kept for pixels no hat covers.
            var fallback: (rgb: SIMD3<Float>, exposure: Float)?
            for (k, bracket) in brackets.enumerated() {
                let base = i * 4
                let rgb = SIMD3(bracket.image.pixels[base], bracket.image.pixels[base + 1], bracket.image.pixels[base + 2])
                guard rgb.x.isFinite, rgb.y.isFinite, rgb.z.isFinite else {
                    throw CaptureError("A bracket contains a value that is not a number.")
                }
                let peak = rgb.max()
                if peak >= white { clipped += 1; continue }
                if peak <= black { dark += 1 }
                if fallback == nil || exposures[k] > (fallback?.exposure ?? 0) { fallback = (rgb, exposures[k]) }
                let w = weight(peak, black: black, white: white) * exposures[k]
                sum += rgb * w / exposures[k]
                total += w
            }
            let x = i % width, y = i / width
            if total > 0 {
                result.set(x, y, (sum / total).clamped(lowerBound: .zero, upperBound: SIMD3(repeating: .greatestFiniteMagnitude)))
            } else if clipped == brackets.count {
                result.set(x, y, .zero, flag: RadianceImage.Flag.clipped)
            } else if dark == brackets.count {
                result.set(x, y, .zero, flag: RadianceImage.Flag.black)
            } else if let fallback {
                // Too dark in the short brackets and clipped in the long ones.
                result.set(x, y, (fallback.rgb / fallback.exposure).clamped(lowerBound: .zero, upperBound: SIMD3(repeating: .greatestFiniteMagnitude)))
            }
        }
        return result
    }
}
