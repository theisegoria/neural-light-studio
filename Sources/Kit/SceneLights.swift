import Foundation
import Darwin
import simd

/// One explicit light. `color` is linear RGB including its relative
/// intensity. Several lights can share a layer and are then mixed by one gain.
/// A point light stores no `kind`, direction or cone, so its saved form is
/// the same as before spot and directional lights existed.
public struct SceneLight: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case spot, directional }

    public var name: String
    public var positionMeters: SIMD3<Float>
    public var color: SIMD3<Float>
    public var layer: Int
    /// Nil is a point light.
    public var kind: Kind?
    /// The unit direction a spot or directional light points along, in world space.
    public var direction: SIMD3<Float>?
    /// Spot cone half-angles in radians, 0 ≤ inner < outer ≤ π/2.
    public var innerConeAngle, outerConeAngle: Float?

    public static let limit = 256

    public init(name: String, positionMeters: SIMD3<Float>, color: SIMD3<Float> = .one, layer: Int = 0) {
        self.name = name
        self.positionMeters = positionMeters
        self.color = color
        self.layer = layer
    }

    /// A spot light with the `KHR_lights_punctual` cone. The defaults are the extension's.
    public static func spot(name: String, positionMeters: SIMD3<Float>, direction: SIMD3<Float>,
                            innerConeAngle: Float = 0, outerConeAngle: Float = .pi/4,
                            color: SIMD3<Float> = .one, layer: Int = 0) -> SceneLight {
        var light = SceneLight(name:name,positionMeters:positionMeters,color:color,layer:layer)
        light.kind = .spot
        light.direction = direction
        light.innerConeAngle = innerConeAngle
        light.outerConeAngle = outerConeAngle
        return light
    }

    /// A directional light: parallel rays along `direction` with no distance falloff.
    public static func directional(name: String, direction: SIMD3<Float>, color: SIMD3<Float> = .one,
                                   layer: Int = 0) -> SceneLight {
        var light = SceneLight(name:name,positionMeters:.zero,color:color,layer:layer)
        light.kind = .directional
        light.direction = direction
        return light
    }

    /// The two cone terms both tracers use: scale, then offset.
    var cone: SIMD2<Float> {
        guard kind == .spot, let inner = innerConeAngle, let outer = outerConeAngle else { return .zero }
        let scale = 1/max(0.001,cos(inner)-cos(outer))
        return SIMD2(scale,-cos(outer)*scale)
    }

    private var shapeIsValid: Bool {
        let unit = direction.map { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite && abs(simd_length($0)-1) < 1e-4 }
        switch kind {
        case nil: return direction == nil && innerConeAngle == nil && outerConeAngle == nil
        case .directional: return unit == true && innerConeAngle == nil && outerConeAngle == nil
        case .spot:
            guard unit == true, let inner = innerConeAngle, let outer = outerConeAngle else { return false }
            return inner >= 0 && inner < outer && outer <= .pi/2
        }
    }

    static func label(_ text: String) -> Bool {
        !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty && text.utf8.count <= 63 &&
            !text.unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
    }

    /// Checks the optional layer names and light rig against the layer count.
    static func validate(_ project: Project) throws {
        guard project.lights != nil || project.layerNames != nil else { return }
        guard let count = Int(exactly: project["layers"]), (1...32).contains(count) else {
            throw StudioError("The active project must have 1–32 layers.")
        }
        for (key,name) in project.layerNames ?? [:] {
            guard key.hasPrefix("lamp"), let index = Int(key.dropFirst(4)), key == Project.layerID(index),
                  (0..<count).contains(index) else {
                throw StudioError("Unknown light layer \(key). This project has \(count) layers.")
            }
            guard label(name) else {
                throw StudioError("Use layer names of 1–63 UTF-8 bytes without control characters.")
            }
        }
        if let lights = project.lights {
            guard (1...limit).contains(lights.count) else {
                throw StudioError("Use 1–\(limit) explicit lights.")
            }
            var names = Set<String>(), used = Set<Int>()
            for light in lights {
                guard label(light.name), names.insert(light.name).inserted else {
                    throw StudioError("Give every light a unique name of 1–63 UTF-8 bytes.")
                }
                let p = light.positionMeters, c = light.color
                guard p.x.isFinite, p.y.isFinite, p.z.isFinite, simd_length_squared(p) < 1e14,
                      c.x.isFinite, c.y.isFinite, c.z.isFinite,
                      simd_reduce_min(c) >= 0, simd_reduce_max(c) > 0, simd_reduce_max(c) <= 1000 else {
                    throw StudioError("Light \(light.name) needs a finite position and a colour from 0 to 1,000.")
                }
                guard light.shapeIsValid else {
                    throw StudioError("Light \(light.name) needs a unit direction for a spot or directional light, and a spot cone with 0 ≤ inner < outer ≤ π/2.")
                }
                guard (0..<count).contains(light.layer) else {
                    throw StudioError("Light \(light.name) uses layer \(light.layer). This project has \(count) layers.")
                }
                used.insert(light.layer)
            }
            guard used.count == count else {
                throw StudioError("Every light layer needs at least one explicit light.")
            }
        }
        var titles = Set<String>()
        for index in 0..<count where !titles.insert(project.layerTitle(index)).inserted {
            throw StudioError("Two light layers are both named \(project.layerTitle(index)).")
        }
    }
}

public extension Project {
    static func layerID(_ index: Int) -> String { "lamp"+String(index) }

    /// The custom name, or the name of the only explicit light in the layer.
    func assignedLayerName(_ index: Int) -> String? {
        if let name = layerNames?[Self.layerID(index)] { return name }
        let members = lightIndices(inLayer:index)
        return members.count == 1 ? lights?[members[0]].name : nil
    }

    func layerTitle(_ index: Int) -> String { assignedLayerName(index) ?? "Lamp \(index+1)" }

    func lightIndices(inLayer index: Int) -> [Int] {
        (lights ?? []).indices.filter { lights?[$0].layer == index }
    }

    /// An empty name restores the default title.
    mutating func renameLayer(_ index: Int, to name: String) throws {
        guard let count = Int(exactly: self["layers"]), (0..<count).contains(index) else {
            throw StudioError("Unknown light layer \(Self.layerID(index)).")
        }
        var next = self
        let text = name.trimmingCharacters(in:.whitespacesAndNewlines)
        var names = next.layerNames ?? [:]
        names[Self.layerID(index)] = text.isEmpty ? nil : text
        next.layerNames = names.isEmpty ? nil : names
        try SceneLight.validate(next)
        self = next
    }

    /// Replaces the light rig. Lights are assigned to contiguous layers in
    /// their given order. The default is one layer per light, up to 32.
    mutating func setLights(_ imported: [SceneLight], layers: Int? = nil) throws {
        guard (1...SceneLight.limit).contains(imported.count) else {
            throw StudioError("Use 1–\(SceneLight.limit) explicit lights.")
        }
        let count = layers ?? min(32,imported.count)
        guard (1...min(32,imported.count)).contains(count) else {
            throw StudioError("Choose 1–\(min(32,imported.count)) layers for \(imported.count) lights.")
        }
        var next = self
        next.lights = nil
        next.layerNames = nil
        next["layers"] = Double(count)
        for i in 0..<32 { next.values.removeValue(forKey:Self.layerID(i)) }
        next.lights = imported.enumerated().map { i,light in
            var light = light
            light.layer = i*count/imported.count
            return light
        }
        try SceneLight.validate(next)
        _ = try BakeScene(next)
        self = next
    }

    /// Returns to the built-in ring. The layer count, gains and names stay.
    mutating func removeLights() { lights = nil }

    /// Moves some lights of one layer into a new last layer. Existing layer
    /// IDs keep their meaning and the new layer starts at the same gain, so
    /// the mixed result is unchanged until the gains diverge.
    @discardableResult
    mutating func splitLayer(_ index: Int, moving: [Int], name: String? = nil) throws -> Int {
        guard let rig = lights else {
            throw StudioError("Import explicit lights first. The built-in ring already has one lamp per layer.")
        }
        guard let count = Int(exactly: self["layers"]), (0..<count).contains(index) else {
            throw StudioError("Unknown light layer \(Self.layerID(index)).")
        }
        guard count < 32 else { throw StudioError("A field holds at most 32 layers.") }
        let members = Set(lightIndices(inLayer:index)), chosen = Set(moving)
        guard !chosen.isEmpty, chosen.count == moving.count, chosen.isSubset(of:members), chosen.count < members.count else {
            throw StudioError("Choose some, but not all, of the lights in \(layerTitle(index)).")
        }
        var next = self
        let gain = Engine.gains(self)[index]
        next["layers"] = Double(count+1)
        var updated = rig
        for i in chosen { updated[i].layer = count }
        next.lights = updated
        next.values[Self.layerID(count)] = Double(gain)
        if let name { try next.renameLayer(count,to:name) }
        try SceneLight.validate(next)
        self = next
        return count
    }

    /// Moves every light of `source` into `target` and removes `source`, the
    /// inverse of a split. Layers after `source` move down by one and keep
    /// their gains and names. Returns the new index of the merged layer.
    ///
    /// The mix is preserved. With equal gains the lights are unchanged. With
    /// different gains the merged layer takes the larger gain and the lights
    /// that came from the quieter layer are dimmed by smaller ÷ larger. A
    /// layer at gain 0 cannot merge with a louder one, because its lights
    /// would be stored dark.
    @discardableResult
    mutating func mergeLayer(_ source: Int, into target: Int, name: String? = nil) throws -> Int {
        guard let rig = lights else {
            throw StudioError("Import explicit lights first. To use fewer built-in lamps, lower the layer count.")
        }
        guard let count = Int(exactly: self["layers"]), (0..<count).contains(source), (0..<count).contains(target) else {
            throw StudioError("Unknown light layer. This project has \(Int(self["layers"])) layers.")
        }
        guard source != target else { throw StudioError("Choose two different layers to merge.") }
        // The same clamped values `Engine.gains` uses, kept in double precision.
        var gains = (0..<count).map { min(3,max(0,values[Self.layerID($0)] ?? self[$0 % 2 == 0 ? "warm":"cool"])) }
        let stored = (0..<count).map { values[Self.layerID($0)] }
        let titles = (0..<count).map { layerNames?[Self.layerID($0)] }
        var updated = rig
        let loud = max(gains[source],gains[target]), quiet = min(gains[source],gains[target])
        // Gains are applied in single precision, so that is how they are compared.
        let differ = Float(loud) != Float(quiet)
        if differ {
            guard quiet > 0 else {
                let muted = gains[source] == 0 ? source : target
                throw StudioError("\(layerTitle(muted)) is at gain 0, so its lights would be stored dark. Raise its gain or match the two gains, then merge.")
            }
            let dimmed = gains[source] < gains[target] ? source : target
            for i in updated.indices where updated[i].layer == dimmed { updated[i].color *= Float(quiet/loud) }
            gains[target] = loud
        }
        for i in updated.indices {
            if updated[i].layer == source { updated[i].layer = target }
            if updated[i].layer > source { updated[i].layer -= 1 }
        }
        var next = self
        for i in 0..<32 { next.values.removeValue(forKey:Self.layerID(i)) }
        next.values["layers"] = Double(count-1)
        var names = [String:String]()
        for old in 0..<count where old != source {
            let new = old > source ? old-1 : old
            // A default gain depends on the layer's position, so a layer that
            // moves, and the merged layer when its gain changed, stores its gain.
            let keepsDefault = stored[old] == nil && new == old && !(old == target && differ)
            if !keepsDefault { next.values[Self.layerID(new)] = old == target && differ ? loud : stored[old] ?? gains[old] }
            names[Self.layerID(new)] = titles[old]
        }
        next.layerNames = names.isEmpty ? nil : names
        next.lights = updated
        let merged = target > source ? target-1 : target
        if let name { try next.renameLayer(merged,to:name) }
        try SceneLight.validate(next)
        self = next
        return merged
    }

    /// Default control values. Explicit lights keep their layer count and
    /// names that no longer match a layer are dropped.
    func resettingControls() -> Project {
        var next = self
        var values = Project().values
        if lights != nil { values["layers"] = self.values["layers"] }
        next.values = values
        let count = Int(next["layers"])
        next.layerNames = layerNames?.filter { key,_ in
            Int(key.dropFirst(4)).map { $0 < count } ?? false
        }
        if next.layerNames?.isEmpty == true { next.layerNames = nil }
        return next
    }

    /// Reads `KHR_lights_punctual` point, spot and directional lights from an embedded glTF scene.
    static func sceneLights(gltf data: Data) throws -> LightImport { try PunctualLights.read(data) }
}

public struct LightImport: Sendable {
    public let lights: [SceneLight]
    /// Dark, unplaced and unknown lights that were left out.
    public let skipped: [String]
}

/// `KHR_lights_punctual` in static glTF 2.0. Placed point, spot and directional lights are used.
struct PunctualLights: Decodable {
    struct Reference: Decodable { let light: Int }
    struct NodeExtensions: Decodable { let KHR_lights_punctual: Reference? }
    struct Node: Decodable {
        let name: String?
        let children: [Int]?
        let matrix, translation, rotation, scale: [Float]?
        let extensions: NodeExtensions?
    }
    struct Spot: Decodable { let innerConeAngle, outerConeAngle: Float? }
    struct Light: Decodable {
        let name: String?
        let color: [Float]?
        let intensity: Float?
        let type: String
        let spot: Spot?
    }
    struct Table: Decodable { let lights: [Light] }
    struct Extensions: Decodable { let KHR_lights_punctual: Table? }
    let asset: GLTF.Asset
    let scenes: [GLTF.Scene]
    let scene: Int?
    let nodes: [Node]
    let extensions: Extensions?

    static func read(_ data: Data) throws -> LightImport {
        let file: Self
        do { file = try JSONDecoder().decode(Self.self,from:data) }
        catch { throw StudioError("Expected a glTF 2.0 scene with valid KHR_lights_punctual entries.") }
        guard file.asset.version == "2.0", file.scenes.indices.contains(file.scene ?? 0) else {
            throw StudioError("Use static glTF 2.0 with a default scene.")
        }
        guard let table = file.extensions?.KHR_lights_punctual?.lights, !table.isEmpty else {
            throw StudioError("This glTF file has no KHR_lights_punctual lights.")
        }
        var placed = [(Int,V3,V3,String?)](), seen = Set<Int>()
        func visit(_ index: Int, parent: simd_float4x4, depth: Int) throws {
            guard file.nodes.indices.contains(index), depth < 128, seen.insert(index).inserted else {
                throw StudioError("Invalid, cyclic or excessively deep glTF hierarchy.")
            }
            let node = file.nodes[index]
            let matrix = try parent * GLTF.transform(matrix:node.matrix,translation:node.translation,
                                                     rotation:node.rotation,scale:node.scale)
            if let id = node.extensions?.KHR_lights_punctual?.light {
                guard table.indices.contains(id) else { throw StudioError("Missing glTF light \(id).") }
                // A light points along its node's local −Z axis.
                let p = matrix.columns.3, z = matrix.columns.2
                placed.append((id,V3(p.x,p.y,p.z),-V3(z.x,z.y,z.z),node.name))
            }
            for child in node.children ?? [] { try visit(child,parent:matrix,depth:depth+1) }
        }
        for root in file.scenes[file.scene ?? 0].nodes { try visit(root,parent:matrix_identity_float4x4,depth:0) }

        var skipped = [String](), found = [(SceneLight,Float)](), used = Set<Int>()
        for (id,position,axis,nodeName) in placed {
            used.insert(id)
            let light = table[id]
            let title = light.name ?? nodeName ?? "Light \(id+1)"
            guard ["point","spot","directional"].contains(light.type) else {
                skipped.append("\(title) (\(light.type))"); continue
            }
            let rgb = light.color ?? [1,1,1], intensity = light.intensity ?? 1
            guard rgb.count == 3, rgb.allSatisfy({ $0.isFinite && $0 >= 0 }), intensity.isFinite, intensity >= 0 else {
                throw StudioError("Light \(title) has an invalid colour or intensity.")
            }
            guard intensity > 0, rgb.contains(where: { $0 > 0 }) else { skipped.append("\(title) (dark)"); continue }
            let color = V3(rgb[0],rgb[1],rgb[2])
            if light.type == "point" {
                found.append((SceneLight(name:title,positionMeters:position,color:color),intensity))
                continue
            }
            let length = simd_length(axis)
            guard length.isFinite, length > 1e-12 else {
                throw StudioError("Light \(title) has no direction. Check its node scale.")
            }
            if light.type == "directional" {
                found.append((.directional(name:title,direction:axis/length,color:color),intensity))
                continue
            }
            let inner = light.spot?.innerConeAngle ?? 0, outer = light.spot?.outerConeAngle ?? .pi/4
            guard inner >= 0, inner < outer, outer <= .pi/2 else {
                throw StudioError("Spot light \(title) needs cone angles with 0 ≤ inner < outer ≤ π/2.")
            }
            found.append((.spot(name:title,positionMeters:position,direction:axis/length,innerConeAngle:inner,
                                outerConeAngle:outer,color:color),intensity))
        }
        for (id,light) in table.enumerated() where !used.contains(id) {
            skipped.append("\(light.name ?? "Light \(id+1)") (not placed in the default scene)")
        }
        guard !found.isEmpty else {
            throw StudioError("No placed lights found. Skipped: \(skipped.joined(separator:", ")).")
        }
        guard found.count <= SceneLight.limit else {
            throw StudioError("Found \(found.count) lights. Use at most \(SceneLight.limit).")
        }
        // Point and spot intensities are candela and directional ones are lux,
        // so each group is scaled by its own largest value.
        let candela = found.filter { $0.0.kind != .directional }.map(\.1).max() ?? 1
        let lux = found.filter { $0.0.kind == .directional }.map(\.1).max() ?? 1
        // Names identify lights in the sidecar, so repeated instances get a suffix.
        var names = Set<String>(), lights = [SceneLight]()
        for (item,intensity) in found {
            var light = item
            var name = String(decoding:light.name.utf8.prefix(56),as:UTF8.self), copy = 2
            if !SceneLight.label(name) { name = "Light \(lights.count+1)" }
            let stem = name
            while !names.insert(name).inserted { name = "\(stem) \(copy)"; copy += 1 }
            light.name = name
            light.color *= intensity/(light.kind == .directional ? lux : candela)
            lights.append(light)
        }
        return LightImport(lights:lights,skipped:skipped)
    }
}

/// Lights in bake-cube units, ready for either tracer.
struct RigLight: Sendable, Equatable {
    var position, color: V3
    var layer: Int
    /// 0 point, 1 spot, 2 directional, as both tracers read it.
    var kind = 0
    var direction = V3.zero
    /// Cone scale and offset for a spot light.
    var cone = SIMD2<Float>.zero

    static func normalized(_ project: Project, origin: V3, extent: Float) throws -> [RigLight]? {
        guard let lights = project.lights else { return nil }
        return try lights.map { light in
            // A directional light has no position. Uniform scaling keeps directions.
            if light.kind == .directional, let axis = light.direction {
                return RigLight(position:.zero,color:light.color,layer:light.layer,kind:2,direction:axis)
            }
            let p = (light.positionMeters-origin)/extent
            guard simd_reduce_min(p) >= -16, simd_reduce_max(p) <= 17 else {
                throw StudioError("Light \(light.name) is more than 16 scene extents from the geometry.")
            }
            guard light.kind == .spot, let axis = light.direction else {
                return RigLight(position:p,color:light.color,layer:light.layer)
            }
            return RigLight(position:p,color:light.color,layer:light.layer,kind:1,direction:axis,cone:light.cone)
        }
    }

    /// The built-in ring, written out as explicit lights in bake-cube units.
    static func ring(_ layers: Int) -> [RigLight] {
        (0..<layers).map { k in
            let theta = 2 * Double.pi * Double(k) / Double(layers)
            return RigLight(position:V3(Float(0.5+0.29*cos(theta)),0.91,Float(0.48+0.27*sin(theta))),
                            color:k % 2 == 0 ? V3(1,0.78,0.51) : V3(0.57,0.81,1),layer:k)
        }
    }

    /// Thirteen floats per light: position, colour, layer index, kind,
    /// direction, cone scale and cone offset.
    static let packedStride = 13
    static func packed(_ lights: [RigLight], layers: Int) throws -> [Float] {
        guard (1...SceneLight.limit).contains(lights.count),
              lights.allSatisfy({ (0..<layers).contains($0.layer) }) else {
            throw StudioError("The light rig does not match this layer count.")
        }
        return lights.flatMap {
            [$0.position.x,$0.position.y,$0.position.z,$0.color.x,$0.color.y,$0.color.z,Float($0.layer),
             Float($0.kind),$0.direction.x,$0.direction.y,$0.direction.z,$0.cone.x,$0.cone.y]
        }
    }
}

/// Display names for the layers of an exported field. The field bytes are
/// unchanged, so NLGT readers that ignore this sidecar keep working.
public struct LightNames: Equatable, Sendable {
    public struct Layer: Codable, Equatable, Sendable {
        public let name: String
        public let lights: [String]?
    }
    private struct File: Codable {
        let format: String
        let layers: [String: Layer]
        let schemaVersion: Int
    }
    public static let format = "neurallight.names"
    public static let fileExtension = "nlightnames"
    public let layers: [Layer]
    public var names: [String] { layers.map(\.name) }

    public init(_ project: Project) throws {
        try SceneLight.validate(project)
        guard let count = Int(exactly: project["layers"]), (1...32).contains(count) else {
            throw StudioError("The active project must have 1–32 layers.")
        }
        layers = (0..<count).map { index in
            Layer(name:project.layerTitle(index),
                  lights:project.lights.map { rig in project.lightIndices(inLayer:index).map { rig[$0].name } })
        }
    }

    public init(_ data: Data) throws {
        guard data.count <= 1 << 20 else { throw StudioError("Layer names are limited to 1 MiB.") }
        let file: File
        do { file = try JSONDecoder().decode(File.self,from:data) }
        catch { throw StudioError("Expected a neurallight.names schema 1 file.") }
        guard file.format == Self.format, file.schemaVersion == 1, (1...32).contains(file.layers.count) else {
            throw StudioError("Expected a neurallight.names schema 1 file with 1–32 layers.")
        }
        var result = [Layer](), titles = Set<String>(), members = Set<String>()
        for index in 0..<file.layers.count {
            guard let layer = file.layers[Project.layerID(index)] else {
                throw StudioError("Layer names must list lamp0 to lamp\(file.layers.count-1) without gaps.")
            }
            guard SceneLight.label(layer.name), titles.insert(layer.name).inserted,
                  (layer.lights ?? []).count <= SceneLight.limit,
                  (layer.lights ?? []).allSatisfy({ SceneLight.label($0) && members.insert($0).inserted }) else {
                throw StudioError("Use unique layer and light names of 1–63 UTF-8 bytes.")
            }
            result.append(layer)
        }
        layers = result
    }

    public func encoded() throws -> Data {
        let table = Dictionary(uniqueKeysWithValues:layers.enumerated().map { (Project.layerID($0.offset),$0.element) })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys,.prettyPrinted,.withoutEscapingSlashes]
        return try encoder.encode(File(format:Self.format,layers:table,schemaVersion:1))
    }

    /// A host calls this before showing names for a loaded field.
    public func validate(layerCount: Int) throws {
        guard layers.count == layerCount else {
            throw StudioError("These names describe \(layers.count) layers. The field has \(layerCount).")
        }
    }

    public static func sidecar(for field: URL) -> URL {
        field.deletingPathExtension().appendingPathExtension(fileExtension)
    }

    /// Resolve the implicit destination before baking. An earlier export with
    /// identical labels is reusable. Never replace a file the user didn't pick.
    static func prepareSidecar(for project: Project, beside field: URL) throws -> (url: URL, bytes: Data?)? {
        guard field.pathExtension.lowercased() != fileExtension else {
            throw StudioError("Choose a field name that does not end in .\(fileExtension).")
        }
        let url = sidecar(for:field)
        let needsNames = project.layerNames != nil || project.lights != nil
        var info = stat()
        if lstat(url.path,&info) != 0, errno == ENOENT {
            guard needsNames else { return nil }
            return (url,try LightNames(project).encoded())
        }
        // Hosts can find an earlier names file even when this export uses
        // defaults. A layer count alone cannot distinguish two different rigs.
        let bytes = try LightNames(project).encoded()
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_size == bytes.count,
              try HistoryTimeline.file(url) == bytes else {
            throw StudioError("Choose another field name. \(url.lastPathComponent) already exists.")
        }
        return needsNames ? (url,nil) : nil
    }

    /// Writes names beside an exported field when the project has custom
    /// names or explicit lights. Returns nil when the defaults apply.
    @discardableResult
    public static func writeSidecar(for project: Project, beside field: URL) throws -> URL? {
        guard let sidecar = try prepareSidecar(for:project,beside:field) else { return nil }
        try sidecar.bytes?.write(to:sidecar.url,options:.withoutOverwriting)
        return sidecar.url
    }
}

enum LightCommand {
    static let names = ["lights","layer-name","layer-split","layer-merge","names"]

    private struct Listing: Encodable {
        struct Layer: Encodable { let id, name: String; let gain: Float; let lights: [Int] }
        let layers: [Layer]
        let lights: [SceneLight]?
        let skipped: [String]?
    }

    private static func listing(_ p: Project, skipped: [String]? = nil) throws -> String {
        let gains = Engine.gains(p)
        let layers = gains.indices.map {
            Listing.Layer(id:Project.layerID($0),name:p.layerTitle($0),gain:gains[$0],lights:p.lightIndices(inLayer:$0))
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys,.prettyPrinted,.withoutEscapingSlashes]
        return String(decoding:try encoder.encode(Listing(layers:layers,lights:p.lights,skipped:skipped)),as:UTF8.self)
    }

    private static func layer(_ id: String, in p: Project) throws -> Int {
        guard id.hasPrefix("lamp"), let index = Int(id.dropFirst(4)), id == Project.layerID(index),
              index < Int(p["layers"]) else {
            throw StudioError("Unknown light layer \(id). This project has \(Int(p["layers"])) layers.")
        }
        return index
    }

    static func run(_ args: [String]) throws -> String {
        guard args.count >= 2 else { throw StudioError(Engine.help) }
        let source = URL(fileURLWithPath:args[1])
        let data = try Data(contentsOf:source)
        let p = try Project.read(data)
        func edit(_ path: String, op: String, params: [String:String] = [:],
                  _ change: (inout Project) throws -> Void) throws -> Project {
            try Engine.editProject(data,source:source,to:URL(fileURLWithPath:path),op:op,params:params,change)
        }
        switch args[0] {
        case "lights" where args.count == 2:
            return try listing(p)
        case "lights" where args.count == 5 && args[2] == "--clear" && args[3] == "--out":
            guard p.lights != nil else { throw StudioError("This project has no explicit lights.") }
            return try listing(edit(args[4],op:"Remove explicit lights") { $0.removeLights() })
        case "lights" where (args.count == 6 || args.count == 8) && args[2] == "--from" && args[4] == "--out":
            var count: Int?
            if args.count == 8 {
                guard args[6] == "--layers", let value = Int(args[7]) else { throw StudioError(Engine.help) }
                count = value
            }
            let found = try Project.sceneLights(gltf:Data(contentsOf:URL(fileURLWithPath:args[3])))
            let next = try edit(args[5],op:"Import lights",params:["lights":String(found.lights.count)]) {
                try $0.setLights(found.lights,layers:count)
            }
            return try listing(next,skipped:found.skipped)
        case "layer-name" where args.count == 6 && args[4] == "--out":
            let index = try layer(args[2],in:p)
            return try listing(edit(args[5],op:"Rename light layer",params:["layer":args[2]]) {
                try $0.renameLayer(index,to:args[3])
            })
        case "layer-split" where (args.count == 7 || args.count == 9) && args[3] == "--lights" && args[5] == "--out":
            var title: String?
            if args.count == 9 {
                guard args[7] == "--name" else { throw StudioError(Engine.help) }
                title = args[8]
            }
            let parts = args[4].split(separator:",",omittingEmptySubsequences:false).map { Int($0) }
            guard !parts.isEmpty, !parts.contains(nil) else { throw StudioError("List light indices such as 0,2.") }
            let index = try layer(args[2],in:p)
            return try listing(edit(args[6],op:"Split light layer",params:["layer":args[2],"lights":args[4]]) {
                try $0.splitLayer(index,moving:parts.compactMap { $0 },name:title)
            })
        case "layer-merge" where (args.count == 7 || args.count == 9) && args[3] == "--from" && args[5] == "--out":
            var title: String?
            if args.count == 9 {
                guard args[7] == "--name" else { throw StudioError(Engine.help) }
                title = args[8]
            }
            let target = try layer(args[2],in:p), source = try layer(args[4],in:p)
            return try listing(edit(args[6],op:"Merge light layers",params:["layer":args[2],"from":args[4]]) {
                try $0.mergeLayer(source,into:target,name:title)
            })
        case "names" where args.count == 4 && args[2] == "--out":
            let url = URL(fileURLWithPath:args[3])
            guard url.pathExtension == LightNames.fileExtension else { throw StudioError(Engine.help) }
            try LightNames(p).encoded().write(to:url,options:.withoutOverwriting)
            return args[3]
        default: throw StudioError(Engine.help)
        }
    }
}
