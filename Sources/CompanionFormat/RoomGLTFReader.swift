import Foundation

/// Reads back the files `RoomGLTF` writes, so the phone can show a capture's room
/// and lamps. It is not a general glTF reader: nodes may only be translated.
extension RoomGLTF {
    private struct File: Decodable {
        struct Reference: Decodable { let light: Int }
        struct NodeExtensions: Decodable { let KHR_lights_punctual: Reference? }
        struct Node: Decodable {
            let name: String?
            let mesh: Int?
            let translation: [Float]?
            let extensions: NodeExtensions?
            let children: [Int]?
            let matrix, rotation, scale: [Float]?
        }
        struct Primitive: Decodable { let attributes: [String: Int]; let indices: Int?; let material: Int?; let mode: Int? }
        struct Mesh: Decodable { let primitives: [Primitive] }
        struct Material: Decodable {
            struct PBR: Decodable { let baseColorFactor: [Float]? }
            let pbrMetallicRoughness: PBR?
        }
        struct Buffer: Decodable { let uri: String; let byteLength: Int }
        struct View: Decodable { let buffer: Int; let byteLength: Int; let byteOffset: Int? }
        struct Accessor: Decodable { let bufferView: Int; let componentType: Int; let count: Int; let type: String }
        struct Light: Decodable { let name: String?; let color: [Float]?; let intensity: Float?; let type: String }
        struct LightTable: Decodable { let lights: [Light] }
        struct Extensions: Decodable { let KHR_lights_punctual: LightTable? }
        let nodes: [Node]
        let meshes: [Mesh]?
        let materials: [Material]?
        let buffers: [Buffer]?
        let bufferViews: [View]?
        let accessors: [Accessor]?
        let extensions: Extensions?
    }

    private static func decode(_ data: Data) throws -> File {
        guard data.count <= 256 << 20, let file = try? JSONDecoder().decode(File.self, from: data) else {
            throw CaptureError("Unreadable glTF in the capture.")
        }
        guard file.nodes.allSatisfy({ $0.children == nil && $0.matrix == nil && $0.rotation == nil && $0.scale == nil
                                      && ($0.translation?.count ?? 3) == 3 }) else {
            throw CaptureError("This glTF uses node transforms the phone does not read.")
        }
        return file
    }

    public static func readRoom(_ data: Data) throws -> [RoomSurface] {
        let file = try decode(data)
        let buffers = try (file.buffers ?? []).map { buffer -> Data in
            guard let comma = buffer.uri.firstIndex(of: ","), buffer.uri[..<comma].hasSuffix(";base64"),
                  let raw = Data(base64Encoded: String(buffer.uri[buffer.uri.index(after: comma)...])),
                  raw.count == buffer.byteLength else { throw CaptureError("Expected embedded base64 glTF buffers.") }
            return raw
        }
        func bytes(_ index: Int, type: String, component: Int, size: Int) throws -> (Data, Int) {
            guard let accessors = file.accessors, let views = file.bufferViews, accessors.indices.contains(index) else {
                throw CaptureError("Invalid glTF accessor.")
            }
            let accessor = accessors[index]
            guard accessor.type == type, accessor.componentType == component, accessor.count >= 0,
                  views.indices.contains(accessor.bufferView) else { throw CaptureError("Unsupported glTF accessor.") }
            let view = views[accessor.bufferView], start = view.byteOffset ?? 0
            guard buffers.indices.contains(view.buffer), start >= 0, accessor.count * size <= view.byteLength,
                  start + view.byteLength <= buffers[view.buffer].count else {
                throw CaptureError("A glTF accessor exceeds its buffer.")
            }
            let buffer = buffers[view.buffer]
            return (buffer.subdata(in: buffer.startIndex + start..<buffer.startIndex + start + accessor.count * size), accessor.count)
        }
        var surfaces = [RoomSurface]()
        for node in file.nodes {
            guard let m = node.mesh, let meshes = file.meshes, meshes.indices.contains(m) else { continue }
            let offset = node.translation.map { SIMD3($0[0], $0[1], $0[2]) } ?? .zero
            for part in meshes[m].primitives {
                guard (part.mode ?? 4) == 4, let p = part.attributes["POSITION"], let i = part.indices else {
                    throw CaptureError("Expected indexed glTF triangles.")
                }
                let (positionBytes, count) = try bytes(p, type: "VEC3", component: 5126, size: 12)
                let (indexBytes, indexCount) = try bytes(i, type: "SCALAR", component: 5125, size: 4)
                var positions = [SIMD3<Float>](repeating: .zero, count: count)
                positionBytes.withUnsafeBytes { raw in
                    for k in 0..<count {
                        func value(_ c: Int) -> Float {
                            Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: k * 12 + c * 4, as: UInt32.self)))
                        }
                        positions[k] = SIMD3(value(0), value(1), value(2)) + offset
                    }
                }
                var indices = [UInt32](repeating: 0, count: indexCount)
                indexBytes.withUnsafeBytes { raw in
                    for k in 0..<indexCount { indices[k] = UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: k * 4, as: UInt32.self)) }
                }
                guard indexCount % 3 == 0, indices.allSatisfy({ Int($0) < count }) else {
                    throw CaptureError("A glTF index exceeds the position count.")
                }
                var color = SIMD3<Float>(repeating: 0.5)
                if let k = part.material, let materials = file.materials, materials.indices.contains(k),
                   let f = materials[k].pbrMetallicRoughness?.baseColorFactor, f.count == 4 {
                    color = SIMD3(f[0], f[1], f[2]).clamped(lowerBound: .zero, upperBound: .one)
                }
                surfaces.append(RoomSurface(name: node.name ?? "surface", baseColor: color, positions: positions, indices: indices))
            }
        }
        return surfaces
    }

    public static func readLamps(_ data: Data) throws -> [Lamp] {
        let file = try decode(data)
        guard let table = file.extensions?.KHR_lights_punctual?.lights else { return [] }
        return try file.nodes.compactMap { node in
            guard let index = node.extensions?.KHR_lights_punctual?.light else { return nil }
            guard table.indices.contains(index) else { throw CaptureError("A glTF node names a missing light.") }
            let light = table[index], c = light.color ?? [1, 1, 1], t = node.translation ?? [0, 0, 0]
            guard c.count == 3 else { throw CaptureError("Invalid glTF light colour.") }
            return Lamp(name: node.name ?? light.name ?? "Lamp", position: SIMD3(t[0], t[1], t[2]),
                        color: SIMD3(c[0], c[1], c[2]), intensity: light.intensity ?? 1)
        }
    }
}
