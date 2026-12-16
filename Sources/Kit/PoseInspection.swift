import CryptoKit
import Foundation
import LightRuntime
import simd

/// A safe reuse boundary for a saved bake. Gain, exposure and the evaluation
/// ray budget can change without changing the receiver geometry or light rig.
struct PoseInputs: Codable, Sendable, Equatable {
    let sceneSHA256: String
    let fieldSHA256: String
    let correctionsSHA256: String?

    init(project: Project, field: Data, corrections: Data?) throws {
        struct Scene: Encodable {
            let gltf: String
            let groups: [LightStateGroup]
            let lights: [SceneLight]?
            let layers, level: Double
        }
        func hash(_ bytes: Data) -> String {
            SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        }
        guard let gltf = project.input, let groups = project.stateGroups else {
            throw StudioError("Use the glTF project that produced this geometry bake.")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let scene = Scene(gltf: hash(gltf), groups: groups, lights: project.lights,
                          layers: project["layers"], level: project["level"])
        sceneSHA256 = hash(try encoder.encode(scene))
        fieldSHA256 = hash(field)
        correctionsSHA256 = corrections.map(hash)
    }
}

extension GeometryBake {
    /// A fresh, posed reference. Held-out observations never enter the fit.
    public func inspectPose(weights: [Float]) throws -> PoseInspection {
        guard let inputs = report.poseInputs else { throw StudioError("Bake these states again to inspect a pose.") }
        return try PoseInspection(geometry: geometry, field: field, corrections: correctionBytes,
                                  weights: weights, gains: report.lamps, rays: traceRays,
                                  exposure: exposure, inputs: inputs)
    }
}

/// Only stationary, held-out receivers carry measurements. Moving geometry
/// affects both the reference rays and the occlusion stencil for this pose.
public struct PoseInspection: Sendable {
    public enum Method: String, Codable, Sendable, CaseIterable {
        case ordered, latent, corrected
    }
    public enum Scope: String, Sendable, CaseIterable {
        case all, blocked, overlap, worse
    }
    public struct Receiver: Codable, Identifiable, Sendable {
        public let id, node: Int
        public let positionMeters, normal: SIMD3<Float>
        public let blockedWeight: Float
        public let activeRows: [Int]
        public let reference, ordered, latent: SIMD3<Float>
        public let corrected: SIMD3<Float>?

        public func value(_ method: Method) -> SIMD3<Float>? {
            switch method {
            case .ordered: ordered
            case .latent: latent
            case .corrected: corrected
            }
        }
        public func error(_ method: Method) -> Float? {
            value(method).map { simd_distance($0, reference) }
        }
        public func luminanceDelta(_ method: Method) -> Float? {
            value(method).map { simd_dot($0 - reference, SIMD3(0.2126, 0.7152, 0.0722)) }
        }
        public func matches(_ scope: Scope, method: Method) -> Bool {
            switch scope {
            case .all: return true
            case .blocked: return blockedWeight > 0
            case .overlap: return activeRows.count >= 2
            case .worse:
                guard let prediction = value(method) else { return false }
                return simd_length_squared(prediction - reference) > simd_length_squared(ordered - reference)
            }
        }
    }

    public struct Metrics: Codable, Sendable {
        public let count: Int
        public let relativeMSE: Double?
        public let peakRGB, rmsRGB, meanExcessY: Double
        public let worseThanOrdered: Int

        fileprivate init?(_ rows: [Receiver], method: Method) {
            guard !rows.isEmpty else { return nil }
            let predicted = rows.compactMap { $0.value(method) }
            guard predicted.count == rows.count else { return nil }
            let errors = ReferenceError(predicted, reference: rows.map(\.reference))
            count = rows.count
            relativeMSE = errors.relativeMSE
            rmsRGB = errors.rmsRGBDistance
            peakRGB = errors.peakRGBDistance
            meanExcessY = rows.reduce(0.0) { $0 + Double(max(0, $1.luminanceDelta(method) ?? 0)) } / Double(count)
            worseThanOrdered = rows.count { $0.matches(.worse, method: method) }
        }
    }

    public struct Comparison: Codable, Sendable {
        public let method: Method
        public let all, blocked, overlap, worse: Metrics?
        public internal(set) var metalPeakRGB: Float?

        public func metrics(_ scope: Scope) -> Metrics? {
            switch scope {
            case .all: all
            case .blocked: blocked
            case .overlap: overlap
            case .worse: worse
            }
        }
    }

    public struct Report: Encodable, Sendable {
        public let format = "neurallight.pose"
        public let schemaVersion = 1
        let poseInputs: PoseInputs
        public let variants: [String]
        public let weights, gains: [Float]
        public let rays, side: Int
        public let receivers: [Receiver]
        public let errorScaleRGB: Float
        public internal(set) var methods: [Comparison]
        public internal(set) var metalDevice: String?

        public var peakMetalDifference: Float? { methods.compactMap(\.metalPeakRGB).max() }
        public var passesMetalCheck: Bool? { peakMetalDifference.map { $0 < 0.0001 } }
    }

    public private(set) var report: Report
    let geometry: StateGeometry
    let scene: BakeScene
    let field: StateField
    let corrections: Data?
    let exposure: Float

    init(project: Project, folder: URL, weights: [Float]) throws {
        struct Metadata: Decodable { let poseInputs: PoseInputs? }
        func read(_ name: String, maxBytes: Int) throws -> Data {
            let url = folder.appendingPathComponent(name)
            let info = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true,
                  let size = info.fileSize, (1...maxBytes).contains(size) else {
                throw StudioError("Invalid geometry bake file: " + name)
            }
            let data = try Data(contentsOf: url)
            guard data.count == size else { throw StudioError("The geometry bake changed while reading it.") }
            return data
        }
        let metadata = try JSONDecoder().decode(Metadata.self, from: read("Report.json", maxBytes: 16 << 20))
        guard let expected = metadata.poseInputs else {
            throw StudioError("This report predates pose inspection. Bake these states again.")
        }
        let file = try read("States.nlight", maxBytes: 8 << 20)
        guard expected.correctionsSHA256 != nil || !FileManager.default.fileExists(
            atPath: folder.appendingPathComponent("States.nlrc").path) else {
            throw StudioError("This bake report does not contain the supplied correction file.")
        }
        let extra = expected.correctionsSHA256 == nil ? nil : try read("States.nlrc", maxBytes: 65_536)
        let inputs = try PoseInputs(project: project, field: file, corrections: extra)
        guard inputs == expected else {
            throw StudioError("The geometry, rig or field differs from this report. Use the matching project and bake.")
        }
        guard let rays = Int(exactly: project["rays"]), let power = Int(exactly: project["level"]),
              (2...4).contains(power) else { throw StudioError("Use whole ray and grid settings.") }
        let field = try StateField(file)
        let geometry = try StateGeometry(project)
        guard field.names == geometry.groups.flatMap({ group in group.variants.map { group.name + " / " + $0.name } }),
              Int(file[8]) == 1 << power else { throw StudioError("The field and geometry variant directory differ.") }
        try self.init(geometry: geometry, field: field, corrections: extra, weights: weights, gains: Engine.gains(project),
                      rays: rays, exposure: exp2(Float(project["exposure"])), inputs: inputs)
    }

    fileprivate init(geometry: StateGeometry, field: StateField, corrections: Data?, weights: [Float],
                     gains: [Float], rays: Int, exposure: Float, inputs: PoseInputs) throws {
        try Task.checkCancellation()
        guard gains.count == field.layers, gains.allSatisfy(\.isFinite) else {
            throw StudioError("Use one finite gain per field layer.")
        }
        if let corrections { try field.validateCorrections(corrections) }
        let pose = try field.checked(weights)
        let scene = try geometry.scene(pose)
        let faces = geometry.queries
        let held = faces.indices.filter { $0 % 7 == 3 }
        let rows = try CPUReference.sample(scene, faces, rays: rays, layers: field.layers, indices: held)
        let side = Int(field.file[8])
        let walls = try ProbeStudy.wallSamples(scene, faces, indices: held, side: side)
        let blockage = Dictionary(uniqueKeysWithValues: walls.map { ($0.index, $0.blockedWeight) })
        let latent = try StateField(field.file, latent: pose)
        let active: [Float] = pose.map { $0 > 0 ? 1 : 0 }
        var receivers = [Receiver]()
        receivers.reserveCapacity(held.count)
        for (j, i) in held.enumerated() {
            if j.isMultiple(of: 256) { try Task.checkCancellation() }
            let f = faces[i], p = scene.origin + f.center * scene.extent, n = f.normal
            let reference = CPUReference.mixed(rows, row: j, gains: gains)
            let ordered = field.decode(p, n, gains, pose)
            let alt = latent.decode(p, n, gains, active)
            let corrected = corrections.map { field.decode(p, n, gains, pose, corrections: $0) }
            guard [reference, ordered, alt, corrected ?? .zero].allSatisfy({ simd_length_squared($0).isFinite }) else {
                throw StudioError("Non-finite pose illumination.")
            }
            receivers.append(Receiver(id: i, node: f.node, positionMeters: p, normal: n,
                blockedWeight: blockage[i] ?? 0, activeRows: field.activeRows(at: p, weights: pose),
                reference: reference, ordered: ordered, latent: alt, corrected: corrected))
        }
        let blocked = receivers.filter { $0.blockedWeight > 0 }
        let overlap = receivers.filter { $0.activeRows.count > 1 }
        let methods = Method.allCases.filter { $0 != .corrected || corrections != nil }
        let measurements = methods.map { method in
            Comparison(method: method, all: Metrics(receivers, method: method),
                       blocked: Metrics(blocked, method: method), overlap: Metrics(overlap, method: method),
                       worse: Metrics(receivers.filter { $0.matches(.worse, method: method) }, method: method))
        }
        // Keep a common scale as the viewer switches method or receiver subset.
        let distances = methods.flatMap { method in receivers.compactMap { $0.error(method) } }.sorted()
        guard !distances.isEmpty else { throw StudioError("This scene has no held-out receivers.") }
        let scale = max(0.000001, distances[(distances.count * 95 - 1) / 100])
        try Task.checkCancellation()
        self.geometry = geometry
        self.scene = scene
        self.field = field
        self.corrections = corrections
        self.exposure = exposure
        report = Report(poseInputs: inputs, variants: field.names, weights: pose, gains: gains,
                        rays: rays, side: side, receivers: receivers, errorScaleRGB: scale, methods: measurements)
    }

    public mutating func verifyMetal() throws {
        report = try metalComparison()
    }

    public func export(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted]
        let data = try encoder.encode(report)
        try Task.checkCancellation()
        try data.write(to: url, options: .withoutOverwriting)
    }

    var summary: String {
        func number(_ value: Double?) -> String { value.map { String(format: "%.6g", $0) } ?? "—" }
        var lines = ["\(report.receivers.count) held-out receivers · \(report.rays) rays per receiver"]
        for m in report.methods {
            var line = "\(m.method.rawValue) · relative MSE \(number(m.all?.relativeMSE))"
            line += " · blocked \(m.blocked?.count ?? 0) / \(number(m.blocked?.relativeMSE))"
            line += " · overlap \(m.overlap?.count ?? 0) / \(number(m.overlap?.relativeMSE))"
            line += " · worse than ordered \(m.all?.worseThanOrdered ?? 0)"
            if let peak = m.metalPeakRGB { line += " · Metal peak ΔRGB \(number(Double(peak)))" }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }
}

private extension StateField {
    func activeRows(at point: V3, weights: [Float]) -> [Int] {
        file.withUnsafeBytes { bytes in
            withUnsafeBytes(of: point) { position in
                weights.indices.filter { i in
                    guard weights[i] > 0, let base = bytes.baseAddress else { return false }
                    let row = nl_state_row(base, UInt32(i))
                    return row.bytes > 0 && nl_door_active(base, base.advanced(by: Int(row.offset)),
                                                           position.bindMemory(to: Float.self).baseAddress) != 0
                }
            }
        }
    }
}
