import Foundation

/// The `studio` block of a Light Reference manifest.
public struct LightReferenceInfo: Codable, Sendable, Equatable {
    public struct GrayCard: Codable, Sendable, Equatable {
        /// The shot the card was read in, for example `01`.
        public var shot: String
        /// Mean linear RGB of the card in that shot's radiance image.
        public var rgb: [Float]
        public var reflectance: Float
        public init(shot: String, rgb: [Float], reflectance: Float = 0.18) {
            self.shot = shot; self.rgb = rgb; self.reflectance = reflectance
        }
    }

    /// Always `relative`: the studio does not convert photometric units.
    public var units: String
    /// The lamps that were lit for each shot, by lamp name, keyed by shot (`01`…).
    public var lampsOn: [String: [String]]
    public var notes: String?
    /// False when a shot came from a processed, tone-mapped format instead of RAW.
    public var linear: Bool?
    public var grayCard: GrayCard?
    /// Flat linear base colour per surface class in `room.gltf`.
    public var surfaceColors: [String: [Float]]?

    public init(lampsOn: [String: [String]], notes: String? = nil, linear: Bool? = nil,
                grayCard: GrayCard? = nil, surfaceColors: [String: [Float]]? = nil) {
        units = "relative"
        self.lampsOn = lampsOn; self.notes = notes; self.linear = linear
        self.grayCard = grayCard; self.surfaceColors = surfaceColors
    }

    public static func shotName(_ index: Int) -> String { String(format: "%02d", index) }
    public static func cameraPath(_ shot: String) -> String { "shots/\(shot)/camera.json" }
    public static func radiancePath(_ shot: String) -> String { "shots/\(shot)/radiance.f32" }
    public static func bracketPath(_ shot: String, _ index: Int, extension ext: String) -> String {
        "shots/\(shot)/bracket-\(index).\(ext)"
    }
    public static let roomPath = "room.gltf", lightsPath = "lights.gltf"

    /// Shot names in order, taken from the camera files the manifest lists.
    public static func shots(_ manifest: CaptureManifest) -> [String] {
        manifest.files(role: CaptureBundle.Role.camera).compactMap { file in
            let parts = file.path.split(separator: "/")
            return parts.count == 3 && parts[0] == "shots" && parts[2] == "camera.json" ? String(parts[1]) : nil
        }.sorted()
    }

    func validate(_ manifest: CaptureManifest) throws {
        guard units == "relative" else { throw CaptureError("Light Reference captures use relative units.") }
        let shots = Set(Self.shots(manifest))
        guard !shots.isEmpty else { throw CaptureError("The capture has no shot with a camera file.") }
        let paths = Set(manifest.files.map(\.path))
        for shot in shots where !paths.contains(Self.radiancePath(shot)) {
            throw CaptureError("Shot \(shot) has no merged radiance image.")
        }
        for shot in lampsOn.keys where !shots.contains(shot) {
            throw CaptureError("The lamp list names shot \(shot), which is not in the capture.")
        }
        if let card = grayCard {
            guard shots.contains(card.shot), card.rgb.count == 3, card.rgb.allSatisfy({ $0.isFinite && $0 >= 0 }),
                  card.reflectance > 0, card.reflectance <= 1 else { throw CaptureError("Invalid gray card reading.") }
        }
        for (name, color) in surfaceColors ?? [:] {
            guard !name.isEmpty, color.count == 3, color.allSatisfy({ (0...1).contains($0) }) else {
                throw CaptureError("Invalid base colour for surface class \(name).")
            }
        }
    }
}

/// `shots/NN/camera.json`: where the camera was and how each bracket was exposed.
public struct ShotCamera: Codable, Sendable, Equatable {
    public struct Lens: Codable, Sendable, Equatable {
        public var device: String
        public var aperture: Float?
        public var lensPosition: Float?
        public var stabilization: String?
        public init(device: String, aperture: Float? = nil, lensPosition: Float? = nil, stabilization: String? = nil) {
            self.device = device; self.aperture = aperture
            self.lensPosition = lensPosition; self.stabilization = stabilization
        }
    }

    /// Width and height of the radiance image in pixels.
    public var imageSize: [Int]
    /// `fx, fy, cx, cy` in pixels of `imageSize`. Pixel rows run downward.
    public var intrinsics: [Float]
    /// Camera-to-world transform, 16 values, column-major, in metres. The camera
    /// looks along its −Z axis with +X right and +Y up, as ARKit defines it.
    public var pose: [Float]
    /// Where the pose came from, for example `ARFrame.camera.transform`, or `none`.
    public var poseSource: String
    /// Seconds per bracket, shortest first.
    public var exposureTimes: [Double]
    public var iso: [Float]
    /// Red, green and blue white balance gains that were locked for the shot.
    public var whiteBalanceGains: [Float]
    public var lens: Lens
    /// `bayer`, `proraw`, `processed` or `synthetic`.
    public var rawFormat: String

    public init(imageSize: [Int], intrinsics: [Float], pose: [Float], poseSource: String,
                exposureTimes: [Double], iso: [Float], whiteBalanceGains: [Float], lens: Lens, rawFormat: String) {
        self.imageSize = imageSize; self.intrinsics = intrinsics; self.pose = pose
        self.poseSource = poseSource; self.exposureTimes = exposureTimes; self.iso = iso
        self.whiteBalanceGains = whiteBalanceGains; self.lens = lens; self.rawFormat = rawFormat
    }

    public var hasPose: Bool { poseSource != "none" }

    public init(_ data: Data) throws {
        do { self = try JSONDecoder().decode(Self.self, from: data) }
        catch { throw CaptureError("Unreadable camera file: \(error.localizedDescription)") }
        try validate()
    }

    public func validate() throws {
        guard imageSize.count == 2, imageSize.allSatisfy({ (1...32768).contains($0) }),
              intrinsics.count == 4, intrinsics.allSatisfy(\.isFinite), intrinsics[0] > 0, intrinsics[1] > 0,
              pose.count == 16, pose.allSatisfy(\.isFinite),
              !exposureTimes.isEmpty, exposureTimes.count == iso.count,
              exposureTimes.allSatisfy({ $0.isFinite && $0 > 0 }), iso.allSatisfy({ $0.isFinite && $0 > 0 }),
              whiteBalanceGains.count == 3, whiteBalanceGains.allSatisfy({ $0.isFinite && $0 > 0 }) else {
            throw CaptureError("The camera file has invalid sizes, intrinsics, pose or exposures.")
        }
    }

    public func encoded() throws -> Data {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    /// The same camera for an image resized to `width` × `height`.
    public func scaled(width: Int, height: Int) -> ShotCamera {
        var copy = self
        let sx = Float(width) / Float(imageSize[0]), sy = Float(height) / Float(imageSize[1])
        copy.imageSize = [width, height]
        copy.intrinsics = [intrinsics[0] * sx, intrinsics[1] * sy, intrinsics[2] * sx, intrinsics[3] * sy]
        return copy
    }
}
