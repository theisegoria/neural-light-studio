import Foundation

/// A linear image with a per-pixel flag, stored as `radiance.f32`.
///
/// File layout: the four bytes `LRF1`, a little-endian UInt32 header length, a
/// JSON header padded with spaces to a multiple of four bytes, then
/// little-endian Float32 values, row-major from the top row, four per pixel:
/// red, green, blue and the flag.
public struct RadianceImage: Sendable, Equatable {
    public enum Flag {
        /// A usable value.
        public static let valid: Float = 0
        /// Clipped in every bracket, so also in the shortest. RGB is zero.
        public static let clipped: Float = 1
        /// Below the black level in every bracket, so also in the longest. RGB is zero.
        public static let black: Float = 2
        /// No data: a camera ray that left the scene, or a masked pixel.
        public static let empty: Float = 3
    }
    public static let magic: [UInt8] = [0x4c, 0x52, 0x46, 0x31]
    public static let headerFormat = "io.github.theisegoria.radiance-f32"

    public let width, height: Int
    /// `width * height * 4` values.
    public var pixels: [Float]

    public init(width: Int, height: Int, pixels: [Float]) throws {
        guard (1...32768).contains(width), (1...32768).contains(height), pixels.count == width * height * 4 else {
            throw CaptureError("A radiance image needs four values per pixel.")
        }
        self.width = width; self.height = height; self.pixels = pixels
    }

    public init(width: Int, height: Int) throws {
        try self.init(width: width, height: height, pixels: [Float](repeating: 0, count: max(0, width * height * 4)))
    }

    public func rgb(_ x: Int, _ y: Int) -> SIMD3<Float> {
        let i = (y * width + x) * 4
        return SIMD3(pixels[i], pixels[i + 1], pixels[i + 2])
    }
    public func flag(_ x: Int, _ y: Int) -> Float { pixels[(y * width + x) * 4 + 3] }
    public mutating func set(_ x: Int, _ y: Int, _ rgb: SIMD3<Float>, flag: Float = Flag.valid) {
        let i = (y * width + x) * 4
        pixels[i] = rgb.x; pixels[i + 1] = rgb.y; pixels[i + 2] = rgb.z; pixels[i + 3] = flag
    }

    private struct Header: Codable {
        var channels = ["r", "g", "b", "flag"]
        var format = RadianceImage.headerFormat
        var height: Int
        var units = "relative"
        var version = 1
        var width: Int
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var header = try encoder.encode(Header(height: height, width: width))
        while header.count % 4 != 0 { header.append(0x20) }
        var data = Data(Self.magic)
        withUnsafeBytes(of: UInt32(header.count).littleEndian) { data.append(contentsOf: $0) }
        data.append(header)
        data.reserveCapacity(data.count + pixels.count * 4)
        pixels.withUnsafeBufferPointer { values in
            // Every Apple platform this builds for is little-endian.
            values.withMemoryRebound(to: UInt8.self) { data.append($0) }
        }
        return data
    }

    public init(_ data: Data) throws {
        let bytes = [UInt8](data.prefix(8))
        guard bytes.count == 8, Array(bytes[0..<4]) == Self.magic else {
            throw CaptureError("Not a radiance.f32 image.")
        }
        let length = Int(bytes[4]) | Int(bytes[5]) << 8 | Int(bytes[6]) << 16 | Int(bytes[7]) << 24
        guard length > 0, length <= 4096, length % 4 == 0, data.count >= 8 + length,
              let header = try? JSONDecoder().decode(Header.self, from: data.subdata(in: data.startIndex + 8..<data.startIndex + 8 + length)),
              header.format == Self.headerFormat, header.version == 1, header.channels == ["r", "g", "b", "flag"],
              (1...32768).contains(header.width), (1...32768).contains(header.height),
              data.count == 8 + length + header.width * header.height * 16 else {
            throw CaptureError("The radiance image header does not match its data.")
        }
        var values = [Float](repeating: 0, count: header.width * header.height * 4)
        values.withUnsafeMutableBytes { target in
            data.withUnsafeBytes { source in
                target.copyMemory(from: UnsafeRawBufferPointer(rebasing: source[(8 + length)...]))
            }
        }
        try self.init(width: header.width, height: header.height, pixels: values)
    }

    /// Box-filter to at most `maxWidth` columns, weighting partial pixels by area.
    public func downsampled(maxWidth: Int) throws -> RadianceImage {
        try downsampled(maxWidth: maxWidth, matte: nil).image
    }

    /// Apply the source-resolution matte before averaging linear light. Keep a
    /// target sample when at least half its footprint is both valid and matte.
    /// Report matte exclusions separately from sensor flags for the fit report.
    public func downsampled(maxWidth: Int, matte: [Bool]?) throws -> (image: RadianceImage, matte: [Bool]?) {
        guard maxWidth >= 1 else { throw CaptureError("Choose a positive comparison width.") }
        guard matte == nil || matte?.count == width * height else {
            throw CaptureError("The matte must match the source image size.")
        }
        guard width > maxWidth else { return (self, matte) }
        let w = maxWidth, h = max(1, Int((Double(height) * Double(w) / Double(width)).rounded()))
        var result = try RadianceImage(width: w, height: h)
        var outputMatte = matte.map { _ in [Bool](repeating: true, count: w * h) }
        // In units of 1/w by 1/h source pixels every output rectangle has
        // exactly this area, even when the source dimensions aren't divisible.
        let area = width * height
        for y in 0..<h {
            if y.isMultiple(of: 16) { try Task.checkCancellation() }
            let y0 = y * height, y1 = y0 + height
            for x in 0..<w {
                let x0 = x * width, x1 = x0 + width
                var sum = SIMD3<Double>.zero
                var kept = 0, masked = 0, clipped = 0, black = 0
                for sy in (y0 / h)...((y1 - 1) / h) {
                    let dy = min(y1, (sy + 1) * h) - max(y0, sy * h)
                    for sx in (x0 / w)...((x1 - 1) / w) {
                        let dx = min(x1, (sx + 1) * w) - max(x0, sx * w)
                        let weight = dx * dy
                        switch flag(sx, sy) {
                        case Flag.valid:
                            if let matte, !matte[sy * width + sx] { masked += weight; continue }
                            sum += SIMD3<Double>(rgb(sx, sy)) * Double(weight)
                            kept += weight
                        case Flag.clipped: clipped += weight
                        case Flag.black: black += weight
                        default: break
                        }
                    }
                }
                if kept * 2 >= area {
                    result.set(x, y, SIMD3<Float>(sum / Double(kept)))
                } else if (kept + masked) * 2 >= area {
                    outputMatte?[y * w + x] = false
                } else {
                    let empty = area - kept - masked - clipped - black
                    let dominant = max(clipped, black, empty)
                    let flag = clipped == dominant ? Flag.clipped : (black == dominant ? Flag.black : Flag.empty)
                    result.set(x, y, .zero, flag: flag)
                }
            }
        }
        return (result, outputMatte)
    }
}
