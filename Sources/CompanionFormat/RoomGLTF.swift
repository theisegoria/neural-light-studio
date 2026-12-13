import Foundation

/// One surface class of a room: triangles that share a name and a flat base colour.
public struct RoomSurface: Sendable, Equatable {
    /// The surface class, written as the glTF node name (for example `wall`).
    public var name: String
    /// Linear base colour, 0…1.
    public var baseColor: SIMD3<Float>
    /// World positions in metres.
    public var positions: [SIMD3<Float>]
    /// Three indices per triangle.
    public var indices: [UInt32]

    public init(name: String, baseColor: SIMD3<Float>, positions: [SIMD3<Float>], indices: [UInt32]) {
        self.name = name; self.baseColor = baseColor; self.positions = positions; self.indices = indices
    }
    public var triangleCount: Int { indices.count / 3 }
}

/// A piece of scanned mesh in its own coordinate system, as ARKit delivers it.
public struct ScanAnchor: Sendable, Equatable {
    /// Anchor-to-world transform, 16 values, column-major.
    public var transform: [Float]
    public var positions: [SIMD3<Float>]
    /// Three indices per triangle.
    public var indices: [UInt32]
    /// One surface class per triangle, for example `wall`.
    public var classes: [String]
    public init(transform: [Float] = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1],
                positions: [SIMD3<Float>], indices: [UInt32], classes: [String]) {
        self.transform = transform; self.positions = positions; self.indices = indices; self.classes = classes
    }
}

/// A lamp the user placed. Written as a `KHR_lights_punctual` point light.
public struct Lamp: Sendable, Equatable, Codable {
    public var name: String
    /// World position in metres.
    public var position: SIMD3<Float>
    /// Linear colour.
    public var color: SIMD3<Float>
    /// Relative strength. The studio scales by the largest value in the file.
    public var intensity: Float
    public init(name: String, position: SIMD3<Float>, color: SIMD3<Float> = .one, intensity: Float = 1) {
        self.name = name; self.position = position; self.color = color; self.intensity = intensity
    }
}

/// Writes the static glTF 2.0 subset Neural Light Studio imports: embedded
/// base64 buffers, dense Float32 positions, UInt32 indices, metres.
public enum RoomGLTF {
    /// The studio importer's limits.
    public static let maximumTriangles = 1_000_000, maximumVertices = 3_000_000

    private struct Document: Encodable {
        struct Asset: Encodable { let generator = "Light Reference"; let version = "2.0" }
        struct Scene: Encodable { let nodes: [Int] }
        struct Node: Encodable {
            var extensions: [String: [String: Int]]?
            var mesh: Int?
            var name: String
            var translation: [Float]?
        }
        struct Primitive: Encodable { let attributes: [String: Int]; let indices: Int; let material: Int; let mode = 4 }
        struct Mesh: Encodable { let name: String; let primitives: [Primitive] }
        struct Material: Encodable {
            struct PBR: Encodable { let baseColorFactor: [Float]; let metallicFactor: Float = 0; let roughnessFactor: Float = 1 }
            let name: String
            let pbrMetallicRoughness: PBR
        }
        struct Buffer: Encodable { let byteLength: Int; let uri: String }
        struct View: Encodable { let buffer = 0; let byteLength: Int; let byteOffset: Int; let target: Int }
        struct Accessor: Encodable {
            let bufferView: Int
            let componentType: Int
            let count: Int
            var max, min: [Float]?
            let type: String
        }
        struct Light: Encodable { let color: [Float]; let intensity: Float; let name: String; let type = "point" }
        struct LightTable: Encodable { let lights: [Light] }
        var accessors: [Accessor]?
        let asset = Asset()
        var bufferViews: [View]?
        var buffers: [Buffer]?
        var extensions: [String: LightTable]?
        var extensionsUsed: [String]?
        var materials: [Material]?
        var meshes: [Mesh]?
        var nodes: [Node]
        let scene = 0
        var scenes: [Scene]
    }

    private static func encode(_ document: Document) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        return try encoder.encode(document)
    }

    /// One node, mesh and material per surface. Empty surfaces are left out.
    public static func room(_ surfaces: [RoomSurface]) throws -> Data {
        let used = surfaces.filter { !$0.indices.isEmpty }
        guard !used.isEmpty else { throw CaptureError("The room has no triangles.") }
        guard used.reduce(0, { $0 + $1.triangleCount }) <= maximumTriangles,
              used.allSatisfy({ $0.positions.count <= maximumVertices }) else {
            throw CaptureError("The room is larger than the studio imports. Decimate it first.")
        }
        var binary = Data()
        var document = Document(accessors: [], bufferViews: [], buffers: [], materials: [], meshes: [], nodes: [],
                                scenes: [.init(nodes: Array(used.indices))])
        for (i, surface) in used.enumerated() {
            guard surface.indices.count % 3 == 0, !surface.name.isEmpty,
                  surface.indices.allSatisfy({ Int($0) < surface.positions.count }),
                  surface.positions.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }),
                  (0...2).allSatisfy({ (0...1).contains(surface.baseColor[$0]) }) else {
                throw CaptureError("Invalid triangles or base colour for surface \(surface.name).")
            }
            var lo = surface.positions[0], hi = lo
            let start = binary.count
            for p in surface.positions {
                lo = pointwiseMin(lo, p); hi = pointwiseMax(hi, p)
                for k in 0..<3 { withUnsafeBytes(of: p[k].bitPattern.littleEndian) { binary.append(contentsOf: $0) } }
            }
            let middle = binary.count
            for index in surface.indices { withUnsafeBytes(of: index.littleEndian) { binary.append(contentsOf: $0) } }
            document.bufferViews?.append(.init(byteLength: middle - start, byteOffset: start, target: 34962))
            document.bufferViews?.append(.init(byteLength: binary.count - middle, byteOffset: middle, target: 34963))
            document.accessors?.append(.init(bufferView: 2 * i, componentType: 5126, count: surface.positions.count,
                                             max: [hi.x, hi.y, hi.z], min: [lo.x, lo.y, lo.z], type: "VEC3"))
            document.accessors?.append(.init(bufferView: 2 * i + 1, componentType: 5125, count: surface.indices.count,
                                             type: "SCALAR"))
            document.materials?.append(.init(name: surface.name, pbrMetallicRoughness:
                .init(baseColorFactor: [surface.baseColor.x, surface.baseColor.y, surface.baseColor.z, 1])))
            document.meshes?.append(.init(name: surface.name, primitives:
                [.init(attributes: ["POSITION": 2 * i], indices: 2 * i + 1, material: i)]))
            document.nodes.append(.init(mesh: i, name: surface.name))
        }
        document.buffers = [.init(byteLength: binary.count,
                                  uri: "data:application/octet-stream;base64," + binary.base64EncodedString())]
        return try encode(document)
    }

    /// Point lights only, one node per lamp, with unique names of 1…63 bytes.
    public static func lights(_ lamps: [Lamp]) throws -> Data {
        guard (1...256).contains(lamps.count), Set(lamps.map(\.name)).count == lamps.count else {
            throw CaptureError("Place 1 to 256 lamps with different names.")
        }
        for lamp in lamps {
            guard (1...63).contains(lamp.name.utf8.count), lamp.name.rangeOfCharacter(from: .controlCharacters) == nil,
                  lamp.intensity.isFinite, lamp.intensity > 0,
                  (0...2).allSatisfy({ lamp.position[$0].isFinite && lamp.color[$0].isFinite && lamp.color[$0] >= 0 }),
                  lamp.color.max() > 0 else {
                throw CaptureError("Invalid name, position, colour or strength for lamp \(lamp.name).")
            }
        }
        let table = Document.LightTable(lights: lamps.map {
            .init(color: [$0.color.x, $0.color.y, $0.color.z], intensity: $0.intensity, name: $0.name)
        })
        let nodes = lamps.enumerated().map { i, lamp in
            Document.Node(extensions: ["KHR_lights_punctual": ["light": i]], name: lamp.name,
                          translation: [lamp.position.x, lamp.position.y, lamp.position.z])
        }
        return try encode(Document(extensions: ["KHR_lights_punctual": table], extensionsUsed: ["KHR_lights_punctual"],
                                   nodes: nodes, scenes: [.init(nodes: Array(lamps.indices))]))
    }
}
