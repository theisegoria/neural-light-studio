import Foundation
import Darwin
import simd

final class FieldCache: @unchecked Sendable {
    private let lock = NSLock()
    // Preserve both sides of a two-document comparison. All mutations stay inside the lock.
    private var recent: [(Project, Bake)] = []
    private let results: @Sendable () -> TrainedResults?
    private let keepsAfter: Duration
    init(results: @escaping @Sendable () -> TrainedResults? = { .current }, keepsAfter: Duration = keptAfter) {
        self.results = results
        self.keepsAfter = keepsAfter
    }

    /// `began` is called only when a training starts, not for a field that is still in memory or was kept on disk.
    func get(_ project: Project, retrain: Bool = false, progress: @escaping @Sendable (Int, Float) -> Void = { _,_ in },
             began: () -> Void = {}) throws -> Bake {
        try lock.withLock {
            try Task.checkCancellation()
            let key = Bake.inputs(project)
            if !retrain, let index = recent.firstIndex(where: { $0.0 == key }) {
                let hit = recent.remove(at: index)
                recent.append(hit)
                return hit.1
            }
            let result: Bake
            if let results = results() {
                let name = try project.trainingKey()
                if !retrain, let kept = try Bake.kept(in: results, key: name, for: key) {
                    result = kept
                } else {
                    began()
                    let start = ContinuousClock.now
                    result = try Bake(key, progress: progress)
                    let time = ContinuousClock.now-start
                    // Before the check below: a changed setting or a closed window doesn't undo a finished training.
                    if retrain || time >= keepsAfter { try result.keep(in: results, key: name, name: project.name, seconds: time/Duration.seconds(1)) }
                }
            } else {
                began()
                result = try Bake(key, progress: progress)
            }
            try Task.checkCancellation()
            recent.removeAll { $0.0 == key }
            if recent.count == 2 { recent.removeFirst() }
            recent.append((key, result))
            return result
        }
    }
}

struct Bake: Sendable {
    let scene: BakeScene
    let patches: [Triangle]
    let rows: [Float]
    let validation: Set<Int>
    let field: Field
    let firstOrder: ProbeGrid
    let probes: ProbeGrid
    let visible: ProbeGrid
    let comparisons = ProbeCache()

    init(_ p: Project, fixedRows: [Float]? = nil, field kept: Field? = nil, progress: @escaping @Sendable (Int,Float) -> Void = { _,_ in }) throws {
        let s = try BakeScene(p)
        let patches = try s.patches()
        let layers = Int(p["layers"])
        let rows = try fixedRows ?? Sampler.run(s, patches, rays: Int(p["rays"]), layers: layers)
        guard (1...32).contains(layers), rows.count == patches.count * (6+3*layers) else {
            throw StudioError("Irradiance data does not match this layer count.")
        }
        var training: [Float] = []
        var validation: Set<Int> = []
        let step = 6 + layers*3
        for i in patches.indices {
            if i%7 == 3 { validation.insert(i); continue }
            training.append(contentsOf: rows[(i*step)..<((i+1)*step)])
        }
        try Task.checkCancellation()
        let model = try kept ?? Field(scene: s, rows: training, side: 1 << Int(p["level"]), layers: layers, epochs: Int(p["epochs"]), progress: progress)
        // No cancellation from here on: a finished training must reach `TrainedResults`.
        firstOrder = ProbeGrid(samples: training, layers: layers, budget: model.bytes.count, visibility: false, order: 1)
        probes = ProbeGrid(samples: training,layers: layers, budget: model.bytes.count,visibility: false)
        visible = ProbeGrid(samples: training,layers: layers, budget: model.bytes.count,visibility: true)
        self.validation = validation
        self.scene = s
        self.patches = patches
        self.rows = rows
        field = model
    }

    func values(_ i: Int, gains: [Float]) -> [V3] {
        let base = i*(6+3*gains.count)+6
        let f = patches[i]
        var reference = V3.zero
        for j in gains.indices {
            let k = base + 3*j
            reference += V3(rows[k],rows[k+1],rows[k+2])*gains[j]
        }
        let world = scene.origin + f.center*scene.extent
        return [reference,field.decode(world,f.normal,gains),
                probes.decode(f.center,f.normal,gains),visible.decode(f.center,f.normal,gains)]
    }

    func compare(_ gains: [Float]) -> [[Double]] {
        var loss = [[Double]](repeating: [0,0,0,0,0],count: 2)
        for i in validation.sorted() {
            let rgb = values(i,gains: gains)
            let center = patches[i].center
            let near = min(simd_reduce_min(center),1-simd_reduce_max(center)) < 0.04
            for set in (near ? [0,1] : [0]) {
                for m in 1...3 { loss[set][m] += Double(simd_length_squared(rgb[m]-rgb[0])) }
                loss[set][0] += Double(simd_length_squared(rgb[0]))
                loss[set][4] += 1
            }
        }
        for set in 0...1 {
            for m in 1...3 { loss[set][m] /= max(1e-10,loss[set][0]) }
        }
        return loss
    }
}

public enum Engine {
    public static let controls = [
        Control("height","Occluder height · m",0.3...1.85,1.2,0.05),
        Control("rays","Rays per sample",8...256,32,8),
        Control("layers","Light layers",1...32,2,1),
        Control("level","Grid exponent",2...4,3,1),
        Control("epochs","Training epochs",1...50,6,1),
        Control("warm","Warm lights",0...3,1,0.05),
        Control("cool","Cool lights",0...3,1,0.05),
        Control("exposure","Exposure · EV",-3...4,1,0.1)
    ]
    public static let modes = ["Reference","Neural","Probes","Visibility","Error"]
    public static let inputExtensions = ["gltf"]
    public static let outputExtension = "nlight"
    public static let help = """
      import <embedded.gltf> --out <project>
      scan <project>
      sample <project> [--cpu] --out samples.f32
      cpu-report <project> [--compare-metal]
      door-study <sample-project>
      door-bake <sample-project> --out <new-folder> [--degrees <0...90>]
      door-decode <folder> <weight> x y z nx ny nz
      state-nodes <project>
      states <project> --groups <groups.json> --out <new-project>
      state-bake <project> --out <new-folder> [--corrections | --joint-corrections] [--refine-endpoints | --balance-endpoints | --condition-decoder] [--require-endpoints]
        Balance refines first, then checks the unit-gain mix on improved multi-layer endpoints.
      state-decode <file.nlight> w1,w2,... x y z nx ny nz [--latent | --corrections States.nlrc]
      state-compare <project> <states-folder> w1,w2,... --out <new-report.json> [--metal]
        Trace held-out receivers at the requested pose using an existing bake. Add --metal to check C99 parity.
      probes <project> --out probes.f32
      export-decoder --out <folder>
      train <project> --out <file.nlight>
      compare <project> [--cpu] [--gpu] [--json] [--out <new-folder>]
      profile-decoder <project>
      layer-study <project>
      curves <project> <file.nlightcurves> --time <seconds> --out <new-project>
      lights <project> [--from <scene.gltf> --out <new-project> [--layers <1...32>] | --clear --out <new-project>]
      layer-name <project> <lampN> <name> --out <new-project>
      layer-split <project> <lampN> --lights <i,j,...> --out <new-project> [--name <name>]
      layer-merge <project> <lampN> --from <lampM> --out <new-project> [--name <name>]
      names <project> --out <file.nlightnames>
      inspect <file.nlight | file.nlightnames>
      decode <file.nlight> x y z nx ny nz
    \(PhotoCommand.help)
    """
    fileprivate static let cache = FieldCache()

    static func gains(_ p: Project) -> [Float] {
        (0..<Int(p["layers"])).map { Float(min(3,max(0,p.values["lamp"+String($0)] ?? p[$0 % 2 == 0 ? "warm":"cool"]))) }
    }

    public static func preview(_ project: Project, mode: Int, time: Double) throws -> Preview {
        guard modes.indices.contains(mode) else { throw StudioError("Unknown display mode.") }
        let bake = try cache.get(project)
        let weights = gains(project)
        let matches = try bake.comparisons.get(bake)
        let exposure = exp2(Float(project["exposure"]))
        var mesh = Mesh()
        var errors = [Float]()
        var sums = [Double](repeating:0,count:4)
        for i in bake.patches.indices {
            let f = bake.patches[i]
            let world = bake.scene.origin+f.center*bake.scene.extent
            let rgb = [CPUReference.mixed(bake.rows,row:i,gains:weights),bake.field.decode(world,f.normal,weights)]
                + matches.packed.prefix(2).map { $0.decode(world,f.normal,weights) }
            let difference = simd_length(rgb[1]-rgb[0])
            if bake.validation.contains(i) {
                errors.append(difference)
                sums[0] += Double(simd_length_squared(rgb[0]))
                for m in 1...3 { sums[m] += Double(simd_length_squared(rgb[0]-rgb[m])) }
            }
            let lit = (rgb[min(3,mode)]*exposure+0.032)*f.color
            let color = mode == 4 ? errorColor(difference) : lit/(1+lit)
            func display(_ v: V3) -> V3 { (v - 0.5) * 1.86 }
            mesh.triangle(display(f.a),display(f.b),display(f.c),color)
        }
        let loss = sums.map { $0/max(1e-12,sums[0]) }
        let metrics = [("Samples","\(bake.patches.count)"),("Field","\(bake.field.bytes.count) B"),
                       ("Neural rMSE",String(format: "%.4f",loss[1])),("SH rMSE",String(format: "%.4f",loss[2])),
                       ("SH + visibility",String(format: "%.4f",loss[3]))]
        return Preview(mesh: mesh,metrics: metrics,curves: [errors.sorted()],labels: ["Held-out absolute error · ascending"])
    }

    public static func export(_ project: Project, to url: URL) throws {
        try exportField(project, to: url) {
            if project.stateGroups != nil { return try GeometryBake(project,study:false).bytes }
            return try cache.get(project).field.bytes
        }
    }

    /// Identify the field the user chose without loading another copy of a large
    /// bake. lstat also distinguishes a missing destination from a dangling link.
    private struct FieldRevision: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modified, changed: SIMD2<Int>

        init?(_ url: URL) throws {
            var info = stat()
            guard lstat(url.path, &info) == 0 else {
                if errno == ENOENT { return nil }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if info.st_mode & S_IFMT == S_IFDIR { throw POSIXError(.EISDIR) }
            guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
                throw StudioError("Choose a regular output file without links.")
            }
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            modified = SIMD2(info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec)
            changed = SIMD2(info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec)
        }
    }

    // Serialize only the short publication step across editor windows. A
    // second export must not adopt labels a failing first export rolls back.
    private static let fieldPublication = NSLock()

    static func exportField(_ project: Project, to url: URL, bake: () throws -> Data) throws {
        guard ![Studio.projectExtension,LightNames.fileExtension].contains(url.pathExtension.lowercased()) else {
            throw StudioError("Choose a field file with the .nlight extension.")
        }
        let original = try FieldRevision(url)
        _ = try LightNames.prepareSidecar(for:project,beside:url)
        let bytes = try bake()
        try Task.checkCancellation()

        // Baking and writing a large field both leave time for another export
        // to create its names file. Keep the old field in place until the last rename.
        let folder = url.deletingLastPathComponent().appendingPathComponent(".nlight-\(UUID().uuidString)")
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: folder) }
        let staged = folder.appendingPathComponent("field")
        try bytes.write(to: staged, options: .withoutOverwriting)
        try Task.checkCancellation()

        func checkDestination() throws {
            try Task.checkCancellation()
            guard try FieldRevision(url) == original else {
                throw StudioError("The field changed during baking. Choose another name or export again.")
            }
        }
        try fieldPublication.withLock {
            // Coordinate app and CLI publishers until the field and its
            // labels are both committed, including a possible rollback.
            let directory = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard directory >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { close(directory) }
            guard flock(directory, LOCK_EX | LOCK_NB) == 0 else {
                if errno == EWOULDBLOCK { throw StudioError("Another export is finishing in this folder. Try again.") }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            try checkDestination()
            try publishWithNames(for: project, beside: url, staging: folder) {
                try checkDestination()
                let status = original == nil
                    ? renamex_np(staged.path, url.path, UInt32(RENAME_EXCL))
                    : rename(staged.path, url.path)
                guard status == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        }
    }

    static func publishWithNames(for project: Project, beside url: URL, staging folder: URL,
                                 publishField: () throws -> Void) throws {
        guard let names = try LightNames.prepareSidecar(for: project, beside: url), let labels = names.bytes else {
            return try publishField() // Default lamps or an existing identical names file.
        }

        let pending = folder.appendingPathComponent("names")
        try labels.write(to: pending, options: .withoutOverwriting)
        var created = stat()
        guard lstat(pending.path, &created) == 0,
              renamex_np(pending.path, names.url.path, UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        do {
            try publishField()
        } catch {
            // Roll back only the unmodified file we created. A competing file,
            // an in-place edit or a newly linked file must stay where it is.
            var current = stat()
            if lstat(names.url.path, &current) == 0, current.st_dev == created.st_dev,
               current.st_ino == created.st_ino, current.st_nlink == 1,
               (try? HistoryTimeline.file(names.url)) == labels {
                unlink(names.url.path)
            }
            throw error
        }
    }

    /// A saved undo or redo step can refer to files beside the source even
    /// when the active project has no links. Keep the whole timeline together.
    @discardableResult
    static func editProject(_ data: Data, source: URL, to output: URL, op: String,
                            params: [String:String] = [:], _ change: (inout Project) throws -> Void) throws -> Project {
        let destination = output.standardizedFileURL
        guard destination.pathExtension == Studio.projectExtension else { throw StudioError(help) }
        var history = try HistoryTimeline(data:data,tool:Studio.cli)
        if history.enrolled {
            var info = stat()
            guard lstat(source.path,&info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  source.standardizedFileURL.deletingLastPathComponent() == destination.deletingLastPathComponent() else {
                throw StudioError("Choose a new .nlightproject beside the original to keep history links valid.")
            }
        }
        let original = try Project.read(history.current)
        var result = original
        try change(&result)
        // Serializing a legacy document can change whitespace alone. Keep
        // the exact bytes on a no-op so its pending redo steps survive.
        let bytes: Data
        if result == original {
            bytes = data
        } else {
            try history.record(result.encoded(),op:op,params:params)
            bytes = try history.encoded()
        }
        try bytes.write(to:destination,options:.withoutOverwriting)
        return result
    }

    public static func run(_ args: [String]) throws -> String {
        guard args.count >= 2 else { throw StudioError(help) }
        if ["state-nodes","states","state-bake","state-decode","state-compare"].contains(args[0]) {
            return try StateCommand.run(args)
        }
        if LightCommand.names.contains(args[0]) { return try LightCommand.run(args) }
        if PhotoCommand.names.contains(args[0]) { return try PhotoCommand.run(args) }
        if args[0] == "inspect", args.count == 2, args[1].hasSuffix("."+LightNames.fileExtension) {
            let names = try LightNames(Data(contentsOf: URL(fileURLWithPath: args[1])))
            return "Layer names v1 · \(names.layers.count) layers\n" + names.layers.enumerated().map {
                Project.layerID($0.offset)+"\t"+$0.element.name+($0.element.lights.map { "\t"+$0.joined(separator:", ") } ?? "")
            }.joined(separator:"\n")
        }
        if args[0] == "export-decoder", args.count == 3, args[1] == "--out" {
            try exportDecoders(to: URL(fileURLWithPath: args[2]))
            return args[2]
        }
        if args[0] == "door-decode", args.count == 9 { return try DoorBake.query(args) }
        let data = try Data(contentsOf: URL(fileURLWithPath: args[1]))
        switch args[0] {
        case "door-bake" where (args.count == 4 || args.count == 6) && args[2] == "--out":
            let angle: Double
            if args.count == 4 { angle = 90 }
            else if args[4] == "--degrees", let value = Double(args[5]) { angle = value }
            else { throw StudioError(help) }
            let door = try DoorBake(Project.read(data),openDegrees:angle)
            try door.export(to:URL(fileURLWithPath:args[3]))
            return "Door patch \(door.patchBytes) B, second field \(door.fieldBytes) B. See \(args[3])/Door.json"
        case "door-study" where args.count == 2:
            let report = try DoorStudy.run(Project.read(data))
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted,.sortedKeys]
            return String(decoding: try encoder.encode(report), as: UTF8.self)
        case "cpu-report" where args.count == 2 || (args.count == 3 && args[2] == "--compare-metal"):
            let report = try CPUReport.run(Project.read(data), compareMetal: args.count == 3)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted,.sortedKeys]
            return String(decoding: try encoder.encode(report), as: UTF8.self)
        case "sample" where args.count == 5 && args[2] == "--cpu" && args[3] == "--out":
            let p = try Project.read(data)
            let rows = try cpuSamples(p)
            try rows.withUnsafeBytes { try Data($0).write(to:URL(fileURLWithPath:args[4]),options:.withoutOverwriting) }
            return args[4]
        case "curves" where args.count == 7 && args[3] == "--time" && args[5] == "--out":
            guard let t = Float(args[4]) else { throw StudioError(help) }
            let curves = try Data(contentsOf: URL(fileURLWithPath: args[2]))
            let url = URL(fileURLWithPath: args[6])
            try editProject(data,source:URL(fileURLWithPath:args[1]),to:url,op:"Apply gains",params:["seconds":String(t)]) {
                $0 = try applyCurves(curves,to:$0,at:t)
            }
            return args[6]
        case "layer-study" where args.count == 2:
            let result = try LayerStudy.run(Project.read(data))
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            return String(decoding: try encoder.encode(result), as: UTF8.self)
        case "import" where args.count == 4 && args[2] == "--out":
            var p = Project()
            p.inputName = URL(fileURLWithPath: args[1]).lastPathComponent
            p.name = p.inputName ?? Studio.sample
            p.input = data
            _ = try BakeScene(p)
            try p.encoded().write(to: URL(fileURLWithPath: args[3]), options: .withoutOverwriting)
            return args[3]
        case "scan":
            let p = try Project.read(data)
            let s = try BakeScene(p)
            return "Triangles: \(s.surfaces.count), extent: \(s.extent) m, field: \(byteCount(p)) bytes"
        case "sample" where args.count == 4 && args[2] == "--out":
            let p = try Project.read(data)
            let scene = try BakeScene(p)
            let samples = try Sampler.run(scene, scene.patches(), rays: Int(p["rays"]), layers: Int(p["layers"]))
            try samples.withUnsafeBytes { try Data($0).write(to: URL(fileURLWithPath:args[3]),options:.withoutOverwriting) }
            return args[3]
        case "probes" where args.count == 4 && args[2] == "--out":
            let bake = try cache.get(Project.read(data))
            try bake.probes.table.withUnsafeBytes { try Data($0).write(to: URL(fileURLWithPath:args[3]),options:.withoutOverwriting) }
            return "Order 2, \(bake.probes.side) cubed, \(bake.field.layers) layers"
        case "train" where args.count == 4 && args[2] == "--out":
            try export(Project.read(data),to: URL(fileURLWithPath: args[3]))
            return args[3]
        case "profile-decoder" where args.count == 2:
            let p = try Project.read(data)
            let shader = try String(contentsOf: decoderDirectory().appendingPathComponent("nlight_decode.metal"), encoding: .utf8)
            let result = try DecodeProfile.measure(cache.get(p), gains: gains(p), shader: shader)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            return String(decoding: try encoder.encode(result), as: UTF8.self)
        case "compare":
            return try compareCommand(Project.read(data),options:Array(args.dropFirst(2)))
        case "inspect":
            if data.starts(with:[0x4e,0x4c,0x50,0x47]) {
                let probe = try PackedProbe(data)
                return "NLPG v1 · \(probe.layers) layers · \(probe.dimensions) · \(data.count) bytes · \(probe.floatCount) float · \(probe.halfCount) half"
            }
            let field = try Field(data)
            if data[4] == 3 {
                let groups = try StateField(data)
                return "NLGT v3 · \(field.layers) layers · \(data.count) bytes\n" + groups.names.enumerated()
                    .map { "\($0.offset)\t\($0.element)" }.joined(separator:"\n")
            }
            return "NLGT v\(field.layers > 8 ? 2 : 1) · \(field.layers) layers · \(data.count) bytes"
        case "decode" where args.count == 8:
            let numbers = args.dropFirst(2).compactMap(Float.init)
            guard numbers.count == 6, numbers.allSatisfy(\.isFinite) else { throw StudioError(help) }
            let n = V3(numbers[3],numbers[4],numbers[5])
            guard simd_length_squared(n) > 0 else { throw StudioError("Expected a nonzero normal.") }
            let point = V3(numbers[0],numbers[1],numbers[2]), axis = simd_normalize(n)
            let result: V3
            if data.starts(with:[0x4e,0x4c,0x50,0x47]) {
                let probe = try PackedProbe(data)
                result = probe.decode(point,axis,Array(repeating:1,count:probe.layers))
            } else {
                let field = try Field(data)
                result = field.decode(point,axis,Array(repeating:1,count:field.layers))
            }
            return "\(result.x) \(result.y) \(result.z)"
        default: throw StudioError(help)
        }
    }
}

extension Engine {
    static func bake(_ p: Project, retrain: Bool, progress: @escaping @Sendable (Int,Float)->Void, began: () -> Void = {}) throws -> Bake {
        try cache.get(p,retrain:retrain,progress:progress,began:began)
    }
}
