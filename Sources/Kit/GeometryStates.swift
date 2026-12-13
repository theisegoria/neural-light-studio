import Foundation
import LightRuntime
import simd

public struct LightVariant: Codable, Equatable, Sendable {
    public var name: String
    public var yawDegrees: Float
    public var offsetMeters: SIMD3<Float>

    public init(name: String, yawDegrees: Float = 0, offsetMeters: SIMD3<Float> = .zero) {
        self.name = name
        self.yawDegrees = yawDegrees
        self.offsetMeters = offsetMeters
    }
}

public struct LightStateGroup: Codable, Equatable, Sendable {
    public var name, base: String
    public var nodeIndices: [Int]
    public var pivotMeters: SIMD3<Float>
    public var variants: [LightVariant]

    public init(name: String,base: String,nodeIndices: [Int],pivotMeters: SIMD3<Float>,variants: [LightVariant]) {
        self.name = name
        self.base = base
        self.nodeIndices = nodeIndices
        self.pivotMeters = pivotMeters
        self.variants = variants
    }

    static func validate(_ groups: [Self],project: Project,scene: BakeScene) throws {
        let available = Set(scene.surfaces.map(\.node))
        var moving = Set<Int>(), names = Set<String>()
        func label(_ text: String) -> Bool {
            !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty && text.utf8.count <= 31 &&
                !text.unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
        }
        guard project.input != nil, (1...64).contains(groups.count),
              groups.reduce(0,{ $0 + $1.variants.count }) <= 64 else {
            throw StudioError("Use an embedded glTF scene and at most 64 non-base variants.")
        }
        for g in groups {
            guard label(g.name), label(g.base), names.insert(g.name).inserted,
                  !g.variants.isEmpty, !g.nodeIndices.isEmpty,
                  simd_length_squared(g.pivotMeters) < 1e14 else {
                throw StudioError("Name every group and its base pose, choose mesh nodes and add at least one variant.")
            }
            for i in g.nodeIndices {
                guard available.contains(i), moving.insert(i).inserted else {
                    throw StudioError("Node \(i) is missing, degenerate or already assigned to another group.")
                }
            }
            var ids: Set = [g.base]
            for variant in g.variants {
                guard label(variant.name), ids.insert(variant.name).inserted,
                      (-180...180).contains(variant.yawDegrees), simd_length_squared(variant.offsetMeters)<1e14 else {
                    throw StudioError("Use unique names up to 31 UTF-8 bytes, a finite offset and a yaw from −180° to 180°.")
                }
            }
        }
        guard !available.subtracting(moving).isEmpty else {
            throw StudioError("Leave at least one static mesh node to receive light.")
        }
    }
}

public struct LightMeshNode: Sendable, Identifiable {
    public let id: Int
    public let name: String
    public let lower, upper: SIMD3<Float>
}

public extension Project {
    func meshNodes() throws -> [LightMeshNode] {
        guard let input else { throw StudioError("Import a glTF scene to define geometry states.") }
        let gltf = try JSONDecoder().decode(GLTF.self,from:input)
        let scene = try BakeScene(self)
        var bounds = [Int:(V3,V3)]()
        for f in scene.surfaces {
            let prev = bounds[f.node] ?? (f.a,f.a)
            bounds[f.node] = (simd_min(prev.0,simd_min(f.a,simd_min(f.b,f.c))),
                              simd_max(prev.1,simd_max(f.a,simd_max(f.b,f.c))))
        }
        return bounds.keys.sorted().compactMap { id in
            guard let pair = bounds[id], gltf.nodes.indices.contains(id) else { return nil }
            return LightMeshNode(id:id,name:gltf.nodes[id].name ?? "Mesh \(id)",
                                 lower:pair.0*scene.extent+scene.origin,upper:pair.1*scene.extent+scene.origin)
        }
    }
}

struct StateGeometry: Sendable {
    let source: BakeScene
    let groups: [LightStateGroup]
    let groupByNode: [Int:Int]
    let queries: [Triangle]

    init(_ p: Project) throws {
        let scene = try BakeScene(p), groups = p.stateGroups ?? []
        try LightStateGroup.validate(groups,project:p,scene:scene)
        var index = [Int:Int]()
        for (i,g) in groups.enumerated() { for node in g.nodeIndices { index[node] = i } }
        var fixed = scene
        fixed.surfaces.removeAll { index[$0.node] != nil }
        self.groups = groups
        groupByNode = index
        source = scene
        queries = try fixed.patches()
    }

    func scene(_ weights: [Float]) throws -> BakeScene {
        var transforms = [Int:(simd_quatf,V3,V3)](), id = 0
        for (i,g) in groups.enumerated() {
            for v in g.variants {
                guard id < weights.count, (0...1).contains(weights[id]) else { throw StudioError("Invalid state weights.") }
                let w = weights[id]
                id += 1
                if w == 0 { continue }
                guard transforms[i] == nil else { throw StudioError("Choose one variant per group.") }
                let q = simd_quatf(angle:v.yawDegrees * w * (.pi/180),axis:[0,1,0])
                transforms[i] = (q,(g.pivotMeters-source.origin)/source.extent,v.offsetMeters*w/source.extent)
            }
        }
        guard id == weights.count else { throw StudioError("Unexpected state weight count.") }
        var scene = source
        for i in scene.surfaces.indices {
            if i.isMultiple(of:1024) { try Task.checkCancellation() }
            let t = scene.surfaces[i]
            guard let group = groupByNode[t.node],let (q,pivot,delta) = transforms[group] else { continue }
            if q.imag == .zero && delta == .zero { continue }
            func update(_ p: V3) -> V3 { pivot+q.act(p-pivot)+delta }
            scene.surfaces[i] = try Triangle(update(t.a),update(t.b),update(t.c),t.color,node:t.node)
        }
        return scene
    }
}

/// One table row for every non-base variant. Order is part of the runtime ABI.
struct LightRow: Sendable {
    let group, variant: Int
    let groupName, baseName, variantName: String
    let mask: UInt32
    let lower,upper: [Int]
    let patch: Data

    func append(to table: inout Data, offset: Int) {
        let words: [UInt32] = [UInt32(group),UInt32(variant),patch.isEmpty ? 0 : UInt32(offset),
                               UInt32(patch.count),mask] + lower.map(UInt32.init) + upper.map(UInt32.init) + [0]
        words.withUnsafeBytes { table.append(contentsOf:$0) }
        for name in [groupName,baseName,variantName] {
            table.append(contentsOf:name.utf8)
            table.append(Data(count:32-name.utf8.count))
        }
    }

    static func pack(base: Field,groups: Int,rows: [Self]) throws -> Data {
        var data = base.bytes, table = Data()
        var offset = base.bytes.count+144*rows.count
        for r in rows {
            r.append(to:&table,offset:offset)
            offset += r.patch.count
        }
        for r in rows { table.append(r.patch) }
        let directory: [UInt32] = [UInt32(base.bytes.count),UInt32(rows.count),UInt32(groups),UInt32(offset),
            base.bytes.withUnsafeBytes { nl_fingerprint($0.baseAddress,$0.count) },
            table.withUnsafeBytes { nl_fingerprint($0.baseAddress,$0.count) }]
        data[4] = 3
        directory.withUnsafeBytes { data.replaceSubrange(40..<64,with:$0) }
        data.append(table)
        guard data.count == offset else { throw StudioError("State directory size mismatch.") }
        return data
    }
}

struct StateField: Sendable {
    let file, prepared: Data
    let count, layers: Int

    init(_ file: Data,latent: [Float]? = nil) throws {
        let size = file.withUnsafeBytes { nl_state_bytes($0.baseAddress,$0.count) }
        guard size > 0 else { throw StudioError("Expected a complete NLGT geometry state file.") }
        let count = Int(file.withUnsafeBytes { $0.loadUnaligned(fromByteOffset:44,as:UInt32.self) })
        if let latent, latent.count != count { throw StudioError("Incorrect variant count.") }
        var storage = Data(count:size)
        let ok = storage.withUnsafeMutableBytes { dst in
            file.withUnsafeBytes { src in
                nl_state_prepare(src.baseAddress,src.count,latent,dst.baseAddress,dst.count)
            }
        }
        guard ok == 1 else { throw StudioError("Could not prepare lighting variants.") }
        self.file = file
        self.prepared = storage
        self.count = count
        layers = Int(file.withUnsafeBytes { $0.loadUnaligned(fromByteOffset:12,as:UInt32.self) })
    }

    func checked(_ weights: [Float]) throws -> [Float] {
        guard file.withUnsafeBytes({ nl_state_weights($0.baseAddress,weights,weights.count) }) == 1 else {
            throw StudioError("Provide one weight per variant from 0 to 1. Select at most one variant in each group.")
        }
        return weights
    }

    func decode(_ p: V3,_ normal: V3,_ gains: [Float],_ weights: [Float],corrections:Data? = nil) -> V3 {
        precondition(gains.count == layers && weights.count == count)
        var result = V3.zero
        file.withUnsafeBytes { file in prepared.withUnsafeBytes { fields in
            withUnsafeBytes(of:p) { position in withUnsafeBytes(of:normal) { n in
                withUnsafeMutableBytes(of:&result) { dst in
                    let point = position.bindMemory(to:Float.self).baseAddress
                    let vector = n.bindMemory(to:Float.self).baseAddress
                    let output = dst.bindMemory(to:Float.self).baseAddress
                    if let corrections {
                        corrections.withUnsafeBytes { extra in
                            nl_decode_corrected_states(file.baseAddress,fields.baseAddress,extra.baseAddress,
                                                       weights,point,vector,gains,output)
                        }
                    } else {
                        nl_decode_states(file.baseAddress,fields.baseAddress,weights,point,vector,gains,output)
                    }
                }
            }}
        }}
        return result
    }

    var names: [String] {
        (0..<count).map { i in
            let start = Int(file.withUnsafeBytes { $0.loadUnaligned(fromByteOffset:40,as:UInt32.self) })+144*i
            func name(_ n: Int) -> String { String(decoding:file[(start+n)..<(start+n+32)].prefix { $0 != 0 },as:UTF8.self) }
            return name(48)+" / "+name(112)
        }
    }
}
