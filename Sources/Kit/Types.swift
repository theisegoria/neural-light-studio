import Foundation
import simd

public struct StudioError: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    /// The shared files use this for text that is not a literal, or is already translated.
    public init(verbatim message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public struct Control: Sendable, Identifiable {
    public let key: String
    public let title: String
    public let range: ClosedRange<Double>
    public let initial: Double
    public let step: Double
    public var id: String { key }
    public init(_ key: String, _ title: String, _ range: ClosedRange<Double>, _ initial: Double, _ step: Double = 0.01) {
        self.key = key
        self.title = title
        self.range = range
        self.initial = initial
        self.step = step
    }
}

public struct Project: Codable, Sendable, Equatable {
    public let format: String
    public private(set) var version: Int
    public var name: String
    public var values: [String: Double] {
        didSet { version = requiredVersion }
    }
    public var input: Data?
    public var inputName: String?
    public var stateGroups: [LightStateGroup]? { didSet { version = requiredVersion } }
    /// Explicit lights. Nil keeps the built-in ring with one lamp per layer.
    public var lights: [SceneLight]? { didSet { version = requiredVersion } }
    /// Optional display names keyed by layer ID (`lamp0`…). Older readers ignore them.
    public var layerNames: [String: String]?
    private var requiredVersion: Int {
        // Version 5 keeps an editor that only knows point lights from baking a
        // spot or directional light as one.
        lights?.contains { $0.kind != nil } == true ? 5 : lights != nil ? 4 : stateGroups != nil ? 3 : (values["layers"] ?? 2) > 8 ? 2 : 1
    }
    public init() {
        format = Studio.identifier
        version = 1
        name = Studio.sample
        values = Dictionary(uniqueKeysWithValues: Engine.controls.map { ($0.key, $0.initial) })
    }

    public subscript(_ key: String) -> Double {
        get { values[key] ?? Engine.controls.first(where: { $0.key == key })?.initial ?? 0 }
        set {
            if key == "layers", (1...32).contains(newValue), newValue.rounded() == newValue {
                for i in Int(newValue)..<32 {
                    values.removeValue(forKey: "lamp"+String(i))
                    layerNames?.removeValue(forKey: "lamp"+String(i))
                }
                if layerNames?.isEmpty == true { layerNames = nil }
            }
            values[key] = newValue
        }
    }

    public static func read(_ data: Data) throws -> Project {
        let project = try HistoryTimeline.decodeDocument(Self.self, from: data, tool: Studio.cli)
        let count = project["layers"]
        guard project.format == Studio.identifier, project.version == project.requiredVersion,
              count.rounded() == count else {
            throw StudioError("This file is for another tool or project version.")
        }
        for control in Engine.controls where !control.range.contains(project[control.key]) {
            throw StudioError("Out of range: \(control.title)")
        }
        try SceneLight.validate(project)
        if let groups = project.stateGroups {
            try LightStateGroup.validate(groups,project:project,scene:BakeScene(project))
        }
        return project
    }

    public func encoded() throws -> Data {
        try SceneLight.validate(self)
        if let groups = stateGroups { try LightStateGroup.validate(groups,project:self,scene:BakeScene(self)) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}

public struct Vertex: Sendable {
    public var position: SIMD3<Float>
    public var normal: SIMD3<Float>
    public var color: SIMD3<Float>
}

public struct Mesh: Sendable {
    public private(set) var vertices: [Vertex] = []
    public init() {}
    public mutating func triangle(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>, _ color: SIMD3<Float>) {
        let n = simd_cross(b-a, c-a)
        let len = simd_length(n)
        guard len.isFinite, len > 0 else { return }
        let normal = n / len
        vertices.append(Vertex(position: a, normal: normal, color: color))
        vertices.append(Vertex(position: b, normal: normal, color: color))
        vertices.append(Vertex(position: c, normal: normal, color: color))
    }

    public mutating func line(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ color: SIMD3<Float>, width: Float = 0.012) {
        let dir = b - a
        guard simd_length_squared(dir) > 1e-15 else { return }
        let axis = simd_normalize(dir)
        let u = simd_normalize(simd_cross(axis, abs(axis.y) < 0.9 ? SIMD3(0,1,0) : SIMD3(1,0,0))) * (width / 2)
        let v = simd_cross(axis, u)
        let ring = [u,v,-u,-v,u]
        for i in 0..<4 {
            let p = ring[i], q = ring[i+1]
            triangle(a+p,b+p,b+q,color)
            triangle(a+p,b+q,a+q,color)
        }
    }

    public mutating func sphere(_ center: SIMD3<Float>, radius: Float, color: SIMD3<Float>) {
        func point(_ i: Int, _ j: Int) -> SIMD3<Float> {
            let x = Float(i) * .pi / 6, y = Float(j) * .pi / 8 - .pi / 2
            return center + SIMD3(cos(y)*cos(x),sin(y),cos(y)*sin(x)) * radius
        }
        for j in 0..<8 {
            for i in 0..<12 {
                let a = point(i,j), b = point(i+1,j), c = point(i+1,j+1), d = point(i,j+1)
                if j > 0 { triangle(a,b,c,color) }
                if j < 7 { triangle(a,c,d,color) }
            }
        }
    }

    public mutating func box(_ center: SIMD3<Float>, size: SIMD3<Float>, color: SIMD3<Float>) {
        let h = size * 0.5
        var corners: [SIMD3<Float>] = []
        for i in 0..<8 {
            let sign = SIMD3<Float>(i & 1 == 0 ? -1:1, i & 2 == 0 ? -1:1, i & 4 == 0 ? -1:1)
            corners.append(center + sign * h)
        }
        for (a,b,c,d) in [(0,1,3,2),(4,6,7,5),(0,4,5,1),(2,3,7,6),(0,2,6,4),(1,5,7,3)] {
            triangle(corners[a], corners[b], corners[c], color)
            triangle(corners[c], corners[d], corners[a], color)
        }
    }
}

public struct Preview: Sendable {
    public let mesh: Mesh
    public let metrics: [(String,String)]
    public let curves: [[Float]]
    public let labels: [String]
    public init(mesh: Mesh, metrics: [(String,String)], curves: [[Float]] = [], labels: [String] = []) {
        self.mesh = mesh
        self.metrics = metrics
        self.curves = curves
        self.labels = labels
    }
}
