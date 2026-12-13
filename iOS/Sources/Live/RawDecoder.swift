import CompanionFormat
import CoreImage
import Foundation

/// Decodes one bracket to linear RGB with every tone adjustment switched off.
enum RawDecoder {
    /// RAW goes through Core Image's RAW filter with no boost, no local tone map,
    /// no gamut mapping, no sharpening and no noise reduction, in sensor orientation.
    /// A processed photo is only linearised from its display encoding, which is why
    /// the capture records it as not linear.
    static func decode(_ bracket: CapturedBracket, maxWidth: Int) throws -> RadianceImage {
        var image: CIImage
        if bracket.isRaw {
            guard let filter = CIRAWFilter(imageData: bracket.data, identifierHint: "com.adobe.raw-image") else {
                throw SourceError("Core Image could not read a RAW bracket.")
            }
            filter.boostAmount = 0
            filter.boostShadowAmount = 0
            filter.baselineExposure = 0
            filter.exposure = 0
            filter.shadowBias = 0
            filter.isGamutMappingEnabled = false
            filter.extendedDynamicRangeAmount = 0
            if filter.isLocalToneMapSupported { filter.localToneMapAmount = 0 }
            if filter.isSharpnessSupported { filter.sharpnessAmount = 0 }
            if filter.isContrastSupported { filter.contrastAmount = 0 }
            if filter.isDetailSupported { filter.detailAmount = 0 }
            if filter.isLuminanceNoiseReductionSupported { filter.luminanceNoiseReductionAmount = 0 }
            if filter.isColorNoiseReductionSupported { filter.colorNoiseReductionAmount = 0 }
            if filter.isMoireReductionSupported { filter.moireReductionAmount = 0 }
            filter.orientation = .up
            let native = filter.nativeSize
            if native.width > CGFloat(maxWidth) { filter.scaleFactor = Float(CGFloat(maxWidth) / native.width) }
            guard let output = filter.outputImage else { throw SourceError("Core Image produced no image for a RAW bracket.") }
            image = output
        } else {
            guard let decoded = CIImage(data: bracket.data, options: [.applyOrientationProperty: false]) else {
                throw SourceError("Core Image could not read a bracket.")
            }
            image = decoded
            if image.extent.width > CGFloat(maxWidth) {
                let scale = CGFloat(maxWidth) / image.extent.width
                image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            }
        }
        let extent = image.extent.integral
        let width = Int(extent.width), height = Int(extent.height)
        guard width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) else {
            throw SourceError("A bracket decoded to an empty image.")
        }
        var pixels = [Float](repeating: 0, count: width * height * 4)
        let context = CIContext(options: [.workingColorSpace: space, .cacheIntermediates: false])
        pixels.withUnsafeMutableBytes { buffer in
            if let base = buffer.baseAddress {
                context.render(image, toBitmap: base, rowBytes: width * 16, bounds: extent, format: .RGBAf, colorSpace: space)
            }
        }
        // The fourth value is alpha from Core Image. In a radiance image it is the flag.
        for i in stride(from: 3, to: pixels.count, by: 4) { pixels[i] = RadianceImage.Flag.valid }
        return try RadianceImage(width: width, height: height, pixels: pixels)
    }
}
