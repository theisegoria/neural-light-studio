import Foundation

// How Light's two trainings go into `TrainedResults` and come back. A result is found again by what reached its trainer.

/// The editor trains by itself after every change. Its own training is kept only when it ran this long, a training that a
/// person started always.
let keptAfter = Duration.seconds(5)

extension Bake {
    /// Raise the number when the trainer or this payload changes. Older results then stay on disk, but are not used.
    private static let trainer = Studio.cli + " field 1"

    private struct Payload: Codable { let rows, field: Data }

    /// The project without what never reaches the sampler or the trainer: gains, exposure and layer names.
    static func inputs(_ project: Project) -> Project {
        var inputs = project
        inputs["exposure"] = 0
        inputs["warm"] = 1
        inputs["cool"] = 1
        for i in 0..<32 { inputs.values.removeValue(forKey: "lamp"+String(i)) }
        inputs.layerNames = nil
        return inputs
    }

    fileprivate static func key(_ project: Project) throws -> String {
        var inputs = inputs(project)
        // Neither the document's name nor its file's changes the light. A missing value means the default.
        inputs.name = ""
        inputs.inputName = nil
        inputs.input = nil
        for control in Engine.controls { inputs.values[control.key] = inputs[control.key] }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return TrainedResults.key(trainer, [try encoder.encode(inputs)] + (project.input.map { [$0] } ?? []))
    }

    func keep(in results: TrainedResults, key: String, name: String, seconds: Double) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let payload = try encoder.encode(Payload(rows: rows.withUnsafeBytes { Data($0) }, field: field.bytes))
        results.store(payload, key: key, name: name, seconds: seconds)
    }

    /// The bake as it was trained, or nil. Its probe grids are fitted again from the same samples.
    static func kept(in results: TrainedResults, key: String, for project: Project) throws -> Bake? {
        guard let data = results.payload(for: key) else { return nil }
        guard let payload = try? PropertyListDecoder().decode(Payload.self, from: data), let field = try? Field(payload.field),
              field.layers == Int(project["layers"]), field.bytes.count == Engine.byteCount(project) else {
            results.setAside(key: key)
            return nil
        }
        let count = payload.rows.count / MemoryLayout<Float>.stride
        let rows = [Float](unsafeUninitializedCapacity: count) { buffer, written in
            written = payload.rows.copyBytes(to: buffer) / MemoryLayout<Float>.stride
        }
        // An error here says nothing about the kept result, so that stays.
        return try Bake(project, fixedRows: rows, field: field)
    }
}

extension Project {
    /// The key of this project's field in `TrainedResults`.
    public func trainingKey() throws -> String { try Bake.key(self) }
}

extension DoorBake {
    private static let trainer = Studio.cli + " door 1"

    private struct Payload: Codable { let base, patch: Data; let report: DoorReport }
    private struct Inputs: Encodable { let level, layers, rays, epochs, openDegrees: Double; let gains: [Float] }

    static func key(_ project: Project, openDegrees: Double = 90) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return TrainedResults.key(trainer, [try encoder.encode(Inputs(level: project["level"], layers: project["layers"], rays: project["rays"],
            epochs: project["epochs"], openDegrees: openDegrees, gains: Engine.gains(project)))])
    }

    /// The door for this project, kept or trained now. `retrain` is for a training that a person started. `began` is
    /// called when a training starts.
    public static func baked(_ project: Project, retrain: Bool = false, began: () -> Void = {}) throws -> DoorBake {
        guard project.input == nil, project.lights == nil, let results = TrainedResults.current else {
            began()
            return try DoorBake(project)
        }
        let key = try key(project)
        if !retrain, let data = results.payload(for: key) {
            if let door = try? DoorBake(kept: data, project) { return door }
            results.setAside(key: key)
        }
        began()
        let start = ContinuousClock.now
        let door = try DoorBake(project), time = ContinuousClock.now-start
        guard retrain || time >= keptAfter else { return door }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let payload = try encoder.encode(Payload(base: door.patch.base.bytes, patch: door.patch.bytes, report: door.report))
        results.store(payload, key: key, name: project.name, seconds: time/Duration.seconds(1))
        return door
    }

    private init(kept data: Data, _ project: Project) throws {
        let payload = try PropertyListDecoder().decode(Payload.self, from: data)
        room = try DoorStudy.room()
        queries = try room.patches()
        report = payload.report
        patch = try DoorPatch(base: Field(payload.base), bytes: payload.patch)
        exposure = exp2(Float(project["exposure"]))
    }
}

extension Engine {
    /// Call it when the person's own export of this project's field is in its place. A copy that is sent to a game is none.
    public static func markExported(_ project: Project) {
        guard let results = TrainedResults.current, let key = try? project.trainingKey() else { return }
        results.markExported(key)
    }

    public static func markDoorExported(_ project: Project) {
        guard let results = TrainedResults.current, let key = try? DoorBake.key(project) else { return }
        results.markExported(key)
    }
}
