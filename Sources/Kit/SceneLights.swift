import Foundation
import simd

/// One explicit point light. `color` is linear RGB including its relative
/// intensity. Several lights can share a layer and are then mixed by one gain.
public struct SceneLight: Codable, Equatable, Sendable {
    public var name: String
    public var positionMeters: SIMD3<Float>
    public var color: SIMD3<Float>
    public var layer: Int

    public static let limit = 256

    public init(name: String, positionMeters: SIMD3<Float>, color: SIMD3<Float> = .one, layer: Int = 0) {
        self.name = name
        self.positionMeters = positionMeters
        self.color = color
        self.layer = layer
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

    /// Reads `KHR_lights_punctual` point lights from an embedded glTF scene.
    static func sceneLights(gltf data: Data) throws -> LightImport { try PunctualLights.read(data) }
}

public struct LightImport: Sendable {
    public let lights: [SceneLight]
    /// Spot, directional and unplaced lights that were left out.
    public let skipped: [String]
}

/// `KHR_lights_punctual` in static glTF 2.0. Only placed point lights are used.
struct PunctualLights: Decodable {
    struct Reference: Decodable { let light: Int }
    struct NodeExtensions: Decodable { let KHR_lights_punctual: Reference? }
    struct Node: Decodable {
        let name: String?
        let children: [Int]?
        let matrix, translation, rotation, scale: [Float]?
        let extensions: NodeExtensions?
    }
    struct Light: Decodable {
        let name: String?
        let color: [Float]?
        let intensity: Float?
        let type: String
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
        var placed = [(Int,V3,String?)](), seen = Set<Int>()
        func visit(_ index: Int, parent: simd_float4x4, depth: Int) throws {
            guard file.nodes.indices.contains(index), depth < 128, seen.insert(index).inserted else {
                throw StudioError("Invalid, cyclic or excessively deep glTF hierarchy.")
            }
            let node = file.nodes[index]
            let matrix = try parent * GLTF.transform(matrix:node.matrix,translation:node.translation,
                                                     rotation:node.rotation,scale:node.scale)
            if let id = node.extensions?.KHR_lights_punctual?.light {
                guard table.indices.contains(id) else { throw StudioError("Missing glTF light \(id).") }
                let p = matrix.columns.3
                placed.append((id,V3(p.x,p.y,p.z),node.name))
            }
            for child in node.children ?? [] { try visit(child,parent:matrix,depth:depth+1) }
        }
        for root in file.scenes[file.scene ?? 0].nodes { try visit(root,parent:matrix_identity_float4x4,depth:0) }

        var skipped = [String](), points = [(String,V3,V3,Float)](), used = Set<Int>()
        for (id,position,nodeName) in placed {
            used.insert(id)
            let light = table[id]
            let title = light.name ?? nodeName ?? "Light \(id+1)"
            guard light.type == "point" else { skipped.append("\(title) (\(light.type))"); continue }
            let rgb = light.color ?? [1,1,1], intensity = light.intensity ?? 1
            guard rgb.count == 3, rgb.allSatisfy({ $0.isFinite && $0 >= 0 }), intensity.isFinite, intensity >= 0 else {
                throw StudioError("Light \(title) has an invalid colour or intensity.")
            }
            guard intensity > 0, rgb.contains(where: { $0 > 0 }) else { skipped.append("\(title) (dark)"); continue }
            points.append((title,position,V3(rgb[0],rgb[1],rgb[2]),intensity))
        }
        for (id,light) in table.enumerated() where !used.contains(id) {
            skipped.append("\(light.name ?? "Light \(id+1)") (not placed in the default scene)")
        }
        guard !points.isEmpty, let peak = points.map(\.3).max() else {
            throw StudioError("No placed point lights found. Skipped: \(skipped.joined(separator:", ")).")
        }
        guard points.count <= SceneLight.limit else {
            throw StudioError("Found \(points.count) point lights. Use at most \(SceneLight.limit).")
        }
        // Names identify lights in the sidecar, so repeated instances get a suffix.
        var names = Set<String>(), lights = [SceneLight]()
        for (title,position,rgb,intensity) in points {
            var name = String(decoding:title.utf8.prefix(56),as:UTF8.self), copy = 2
            if !SceneLight.label(name) { name = "Light \(lights.count+1)" }
            let stem = name
            while !names.insert(name).inserted { name = "\(stem) \(copy)"; copy += 1 }
            lights.append(SceneLight(name:name,positionMeters:position,color:rgb*(intensity/peak)))
        }
        return LightImport(lights:lights,skipped:skipped)
    }
}

/// Lights in bake-cube units, ready for either tracer.
struct RigLight: Sendable, Equatable {
    var position, color: V3
    var layer: Int

    static func normalized(_ project: Project, origin: V3, extent: Float) throws -> [RigLight]? {
        guard let lights = project.lights else { return nil }
        return try lights.map { light in
            let p = (light.positionMeters-origin)/extent
            guard simd_reduce_min(p) >= -16, simd_reduce_max(p) <= 17 else {
                throw StudioError("Light \(light.name) is more than 16 scene extents from the geometry.")
            }
            return RigLight(position:p,color:light.color,layer:light.layer)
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

    /// Seven floats per light: position, colour and layer index.
    static func packed(_ lights: [RigLight], layers: Int) throws -> [Float] {
        guard (1...SceneLight.limit).contains(lights.count),
              lights.allSatisfy({ (0..<layers).contains($0.layer) }) else {
            throw StudioError("The light rig does not match this layer count.")
        }
        return lights.flatMap { [$0.position.x,$0.position.y,$0.position.z,$0.color.x,$0.color.y,$0.color.z,Float($0.layer)] }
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

    /// Writes names beside an exported field when the project has custom
    /// names or explicit lights. Returns nil when the defaults apply.
    @discardableResult
    public static func writeSidecar(for project: Project, beside field: URL) throws -> URL? {
        guard project.layerNames != nil || project.lights != nil else { return nil }
        let url = sidecar(for:field)
        guard url != field else { throw StudioError("Choose a field name that does not end in .\(fileExtension).") }
        try LightNames(project).encoded().write(to:url,options:.atomic)
        return url
    }
}

enum LightCommand {
    static let names = ["lights","layer-name","layer-split","names"]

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

    /// Records the edit in the document's own history when it keeps one, so
    /// `history undo` restores the previous rig, names and gains.
    private static func edit(_ data: Data, _ path: String, op: String, params: [String:String] = [:],
                             _ change: (inout Project) throws -> Void) throws -> Project {
        let url = URL(fileURLWithPath:path)
        guard url.pathExtension == Studio.projectExtension else { throw StudioError(Engine.help) }
        var history = try HistoryTimeline(data:data,tool:Studio.cli)
        var p = try Project.read(history.current)
        try change(&p)
        try history.record(p.encoded(),op:op,params:params)
        try history.encoded().write(to:url,options:.withoutOverwriting)
        return p
    }

    static func run(_ args: [String]) throws -> String {
        guard args.count >= 2 else { throw StudioError(Engine.help) }
        let data = try Data(contentsOf:URL(fileURLWithPath:args[1]))
        let p = try Project.read(data)
        switch args[0] {
        case "lights" where args.count == 2:
            return try listing(p)
        case "lights" where args.count == 5 && args[2] == "--clear" && args[3] == "--out":
            guard p.lights != nil else { throw StudioError("This project has no explicit lights.") }
            return try listing(edit(data,args[4],op:"Remove explicit lights") { $0.removeLights() })
        case "lights" where (args.count == 6 || args.count == 8) && args[2] == "--from" && args[4] == "--out":
            var count: Int?
            if args.count == 8 {
                guard args[6] == "--layers", let value = Int(args[7]) else { throw StudioError(Engine.help) }
                count = value
            }
            let found = try Project.sceneLights(gltf:Data(contentsOf:URL(fileURLWithPath:args[3])))
            let next = try edit(data,args[5],op:"Import lights",params:["lights":String(found.lights.count)]) {
                try $0.setLights(found.lights,layers:count)
            }
            return try listing(next,skipped:found.skipped)
        case "layer-name" where args.count == 6 && args[4] == "--out":
            let index = try layer(args[2],in:p)
            return try listing(edit(data,args[5],op:"Rename light layer",params:["layer":args[2]]) {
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
            return try listing(edit(data,args[6],op:"Split light layer",params:["layer":args[2],"lights":args[4]]) {
                try $0.splitLayer(index,moving:parts.compactMap { $0 },name:title)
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
