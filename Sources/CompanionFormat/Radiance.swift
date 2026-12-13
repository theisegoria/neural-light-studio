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

    /// Box-filters to at most `maxWidth` columns. A target pixel is valid when at
    /// least half of its source pixels are; otherwise it takes the commonest flag.
    public func downsampled(maxWidth: Int) throws -> RadianceImage {
        guard maxWidth >= 1 else { throw CaptureError("Choose a positive comparison width.") }
        guard width > maxWidth else { return self }
        let w = maxWidth, h = max(1, Int((Double(height) * Double(w) / Double(width)).rounded()))
        var result = try RadianceImage(width: w, height: h)
        for y in 0..<h {
            let y0 = y * height / h, y1 = max(y0 + 1, (y + 1) * height / h)
            for x in 0..<w {
                let x0 = x * width / w, x1 = max(x0 + 1, (x + 1) * width / w)
                var sum = SIMD3<Float>.zero, valid = 0, counts = [0, 0, 0, 0]
                for sy in y0..<y1 {
                    for sx in x0..<x1 {
                        let f = flag(sx, sy)
                        if f == Flag.valid { sum += rgb(sx, sy); valid += 1 }
                        else { counts[min(3, max(1, Int(f)))] += 1 }
                    }
                }
                let total = (y1 - y0) * (x1 - x0)
                if valid * 2 >= total { result.set(x, y, sum / Float(valid)) }
                else {
                    let worst = (1...3).max { counts[$0] < counts[$1] } ?? 3
                    result.set(x, y, .zero, flag: Float(worst))
                }
            }
        }
        return result
    }
}
