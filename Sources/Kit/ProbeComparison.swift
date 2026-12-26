import Foundation
import Baker
import LightRuntime
import simd

/// One file for every baseline. The measured decoder samples these bytes directly.
struct PackedProbe: Sendable {
    let bytes: Data
    let layers: Int
    let dimensions: [Int]
    let floatCount: Int
    let halfCount: Int

    struct Layout {
        let shape: SIMD3<Int>
        let count, wide: Int
        init(layers: Int, bands: Int, visibility: Bool, budget: Int) throws {
            guard (1...32).contains(layers), [4,9].contains(bands),
                  (64...1_048_576).contains(budget), budget.isMultiple(of:2) else {
                throw StudioError("Unsupported probe grid budget.")
            }
            let available = (budget-64)/2, width = 3*(layers*bands+(visibility ? 1:0))
            // Grow one complete plane at a time, favouring the horizontal axes.
            // Never reserve unused padding or exceed one cell of anisotropy.
            var xyz = SIMD3<Int>(repeating:2), slot = 0
            let axes = [0,2,1]
            func elements(_ v: SIMD3<Int>) -> Int { v.x*v.y*v.z*width }
            while true {
                var next = xyz
                next[axes[slot]] += 1
                if next.x>32 || elements(next)>available { break }
                xyz = next
                slot = (slot+1)%3
            }
            shape = xyz
            count = elements(xyz)
            wide = available-count
            guard (0...count).contains(wide) else { throw StudioError("No byte-matched grid for this budget.") }
        }
    }

    init(_ data: Data) throws {
        var h = NLProbeHeader()
        guard data.withUnsafeBytes({ nl_probe_validate($0.baseAddress,$0.count) == 1 }) else {
            throw StudioError("Invalid NLPG probe grid or checksum.")
        }
        _ = withUnsafeMutableBytes(of:&h) { data.copyBytes(to:$0) }
        layers = Int(h.layers)
        dimensions = [Int(h.nx),Int(h.ny),Int(h.nz)]
        floatCount = Int(h.wide)
        halfCount = Int(h.scalars-h.wide)
        bytes = data
    }

    init(scene: BakeScene, samples: [Float], layers: Int, order: Int,
         visibility: Bool, budget: Int) throws {
        let bands = order==1 ? 4:9
        let layout = try Layout(layers:layers,bands:bands,visibility:visibility,budget:budget)
        let grid = ProbeGrid(samples:samples,layers:layers,budget:budget,visibility:visibility,
                             order:order,dimensions:layout.shape)
        try Task.checkCancellation()
        let n = layout.shape
        let cells = n.x*n.y*n.z
        var head = NLProbeHeader()
        head.magic = 0x47504c4e
        head.version = 1
        head.nx = UInt32(n.x)
        head.ny = UInt32(n.y)
        head.nz = UInt32(n.z)
        head.layers = UInt32(layers)
        head.bands = UInt32(bands)
        head.visibility = visibility ? 1:0
        head.scalars = UInt32(layout.count)
        head.wide = UInt32(layout.wide)
        head.origin = (scene.origin.x,scene.origin.y,scene.origin.z)
        head.extent = scene.extent
        head.bytes = UInt32(budget)
        var data = Data(count:budget)
        data.withUnsafeMutableBytes { buffer in
            // The mean surface position and low-order coefficients receive
            // binary32 first. Remaining planes are rounded to binary16.
            var index = 0
            func plane(_ offset: Int) {
                for cell in 0..<cells {
                    let value = grid.table[grid.width*cell+offset]
                    if index<layout.wide {
                        buffer.storeBytes(of:value,toByteOffset:64+4*index,as:Float.self)
                    } else {
                        buffer.storeBytes(of:Float16(value).bitPattern,toByteOffset:64+2*(layout.wide+index),as:UInt16.self)
                    }
                    index += 1
                }
            }
            if visibility { for c in (grid.width-3)..<grid.width { plane(c) } }
            for b in 0..<bands { for c in 0..<(3*layers) { plane(c*bands+b) } }
            withUnsafeBytes(of:head) { buffer.copyMemory(from:$0) }
            let hash = nl_probe_checksum(buffer.baseAddress,buffer.count)
            buffer.storeBytes(of:hash,toByteOffset:60,as:UInt32.self)
        }
        try self.init(data)
    }

    func decode(_ p: V3,_ n: V3,_ gains: [Float]) -> V3 {
        precondition(gains.count == layers)
        var result = V3.zero
        bytes.withUnsafeBytes { payload in
            withUnsafeBytes(of:p) { point in
                withUnsafeBytes(of:n) { normal in
                    withUnsafeMutableBytes(of:&result) { rgb in
                        nl_probe_decode(payload.baseAddress,point.bindMemory(to:Float.self).baseAddress,
                            normal.bindMemory(to:Float.self).baseAddress,gains,rgb.bindMemory(to:Float.self).baseAddress)
                    }
                }
            }
        }
        return result
    }
}

public struct WallSample: Codable, Sendable {
    public let index: Int
    public let positionMeters: SIMD3<Float>
    public let normal: SIMD3<Float>
    public let blockedWeight: Float
}

struct ProbeStudy: Sendable {
    let packed: [PackedProbe]
    let held: [Int]
    let boundary: [Int]
    let walls: [WallSample]

    static func wallSamples(_ scene: BakeScene, _ queries: [Triangle], indices: [Int], side: Int) throws -> [WallSample] {
        guard !indices.isEmpty else { return [] }
        guard (2...128).contains(side), !scene.surfaces.isEmpty, indices.allSatisfy(queries.indices.contains),
              let count = Int32(exactly:scene.surfaces.count), let rows = Int32(exactly:indices.count)
        else { throw StudioError("Invalid scene or probe stencil.") }
        var triangles = [Float](), positions = [Float]()
        triangles.reserveCapacity(scene.surfaces.count*12)
        for (i,f) in scene.surfaces.enumerated() {
            if i.isMultiple(of:1024) { try Task.checkCancellation() }
            for p in [f.a,f.b,f.c,f.color] { triangles.append(p.x); triangles.append(p.y); triangles.append(p.z) }
        }
        for i in indices {
            let q = queries[i].center
            positions.append(contentsOf:[q.x,q.y,q.z])
        }
        var blocked = [Float](repeating:0,count:indices.count)
        let ok = nl_visibility_stencil(triangles,count,positions,rows,Int32(side),&blocked) { Task.isCancelled ? 1:0 }
        try Task.checkCancellation()
        guard ok == 1 else { throw StudioError("Could not trace probe visibility.") }
        return indices.indices.compactMap { j in
            guard blocked[j] > 0.000001 else { return nil }
            let f = queries[indices[j]]
            return WallSample(index:indices[j],positionMeters:scene.origin+f.center*scene.extent,
                              normal:f.normal,blockedWeight:blocked[j])
        }
    }

    init(_ b: Bake) throws {
        let layers = b.field.layers, width = 6+3*layers
        var training = [Float]()
        training.reserveCapacity(b.rows.count)
        for i in b.patches.indices where !b.validation.contains(i) {
            training.append(contentsOf:b.rows[(i*width)..<(i*width+width)])
        }
        packed = try [(2,false),(2,true),(1,false)].map { order,visibility in
            try Task.checkCancellation()
            return try PackedProbe(scene:b.scene,samples:training,layers:layers,order:order,
                                   visibility:visibility,budget:b.field.bytes.count)
        }
        held = b.validation.sorted()
        boundary = held.filter {
            let c = b.patches[$0].center
            return min(simd_reduce_min(c),1-simd_reduce_max(c))<0.04
        }
        let side = b.field.bytes.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset:8,as:UInt32.self)) }
        walls = try Self.wallSamples(b.scene,b.patches,indices:held,side:side)
    }
}

/// Keep training independent of display exposure, lighting gains and marker changes.
final class ProbeCache: @unchecked Sendable {
    private let lock = NSLock()
    private var study: ProbeStudy?
    private let referenceLock = NSLock()
    private var referenceRows: [Float]?

    /// Each Bake owns its own cache, including its geometry, rig and ray budget.
    /// Trace once before mixing gains. Keep Metal callers independent of this
    /// lock so switching tracers need not wait for a CPU trace to finish.
    func cpuReference(_ trace: () throws -> [Float]) throws -> [Float] {
        try referenceLock.withLock {
            try Task.checkCancellation()
            if let referenceRows { return referenceRows }
            let rows = try trace()
            try Task.checkCancellation()
            referenceRows = rows
            return rows
        }
    }

    func get(_ bake: Bake) throws -> ProbeStudy {
        try lock.withLock {
            try Task.checkCancellation()
            if let study { return study }
            let result = try ProbeStudy(bake)
            try Task.checkCancellation()
            study = result
            return result
        }
    }
}

struct ProbeReport: Encodable, Sendable {
    let format = "NLPG comparison 1"
    let referenceTracer: String
    let sampleCount, heldOutCount, boundaryCount: Int
    let leakSetCount, finestCells: Int
    let gains: [Float]
    let fileNames: [String]
    let methods: [Measurement]
    let wallSamples: [WallSample]
    let directLightIncluded = false
    let geometry = "Base pose"
    let rule = "Held-out receiver, total blocked trilinear weight > 0.000001 on a shared centre-sampled finest grid."

    /// Keep undefined errors and unmeasured timings distinct from true zeros.
    func qualitySummary() throws -> String {
        guard let bytes = methods.first?.bytes, bytes > 0, methods.count == 4,
              Set(methods.map(\.id)).count == methods.count,
              methods.allSatisfy({ $0.bytes == bytes }), leakSetCount <= heldOutCount else {
            throw StudioError("Expected four distinct decoders at the same storage budget.")
        }
        func number(_ value: Double?) -> String {
            guard let value, value.isFinite else { return "—" }
            return String(format:"%.6g",locale:Locale(identifier:"en_US_POSIX"),value)
        }
        var lines = ["# Lighting quality", "",
            "\(referenceTracer) reference · \(bytes) bytes per method · \(heldOutCount) held-out receivers · \(leakSetCount) at risk of wall leakage",
            "", "| Decoder | Held-out relative MSE | Leak-set relative MSE | Excess Y | CPU µs for all queries | GPU ns/query | Max GPU–C RGB distance |",
            "|---|---:|---:|---:|---:|---:|---:|"]
        for m in methods {
            let row = [m.id, number(m.heldOut), number(m.leakSet), number(m.meanExcessLuminance),
                       number(m.microseconds), number(m.gpu?.nanosecondsPerPoint),
                       number(m.gpu.map { Double($0.maxReferenceDistance) })]
            lines.append("| " + row.joined(separator:" | ") + " |")
        }
        if let device = methods.first?.gpu?.device { lines += ["", "GPU measurements on " + device + "."] }
        lines += ["", "Lower values are better. Excess Y measures overestimated luminance on the common leak set.",
                  "A dash marks an undefined error or an unmeasured value. Decoder timing excludes scene rendering.", ""]
        return lines.joined(separator:"\n")
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys,.prettyPrinted,.withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}

struct ProbePackage: Sendable {
    let study: ProbeReport
    let files: [Data]

    func export(to url: URL) throws {
        let fm = FileManager.default
        guard !fm.fileExists(atPath:url.path) else { throw StudioError("Select a new comparison folder.") }
        let temp = url.deletingLastPathComponent().appendingPathComponent(".nlpg-"+UUID().uuidString)
        try fm.createDirectory(at:temp,withIntermediateDirectories:false)
        defer { try? fm.removeItem(at:temp) }
        for (name,bytes) in zip(study.fileNames,files) {
            try Task.checkCancellation()
            try bytes.write(to:temp.appendingPathComponent(name))
        }
        try study.encoded().write(to:temp.appendingPathComponent("Visibility.json"))
        try study.qualitySummary().write(to:temp.appendingPathComponent("Quality.md"),atomically:true,encoding:.utf8)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys,.prettyPrinted]
        try encoder.encode(study.methods).write(to:temp.appendingPathComponent("Comparison.json"))
        try Engine.exportDecoders(to:temp)
        try Task.checkCancellation()
        try fm.moveItem(at:temp,to:url)
    }
}

extension Comparison {
    public func exportComparison(to url: URL) throws {
        guard let package else { throw StudioError("Run Compare before exporting the comparison.") }
        try package.export(to:url)
    }
}

extension Engine {
    static func compareCommand(_ project: Project, options: [String]) throws -> String {
        var flags = options, destination: URL?
        if let i = flags.firstIndex(of:"--out") {
            guard i+1<flags.count, !flags[i+1].isEmpty, !flags[i+1].hasPrefix("--") else { throw StudioError(help) }
            destination = URL(fileURLWithPath:flags[i+1])
            flags.removeSubrange(i...(i+1))
        }
        guard Set(flags).count==flags.count, Set(flags).isSubset(of:["--cpu","--gpu","--json"]) else { throw StudioError(help) }
        let result = try comparison(project,retrain:false,mark:false,cpuReference:flags.contains("--cpu"),
                                    profileGPU:flags.contains("--gpu"),render:false) { _,_ in }
        guard let report = result.package?.study else { throw StudioError("No measurement report.") }
        if let destination { try result.exportComparison(to:destination) }
        if flags.contains("--json") { return String(decoding:try report.encoded(),as:UTF8.self) }
        func display(_ x: Double?) -> String { x.map { String(format:"%.7g",$0) } ?? "—" }
        var lines = ["Method\tPayload (B)\tHeld-out relative MSE\tLeak set relative MSE\tBoundary relative MSE\tMean excess Y\tCPU ms\tGPU ns/query"]
        for m in report.methods {
            let numbers: [Double?] = [m.heldOut,m.leakSet,m.boundary,m.meanExcessLuminance,m.microseconds/1000,m.gpu?.nanosecondsPerPoint]
            lines.append(([m.id,String(m.bytes)]+numbers.map(display)).joined(separator:"\t"))
        }
        lines.append("Base pose · \(report.referenceTracer) · \(report.heldOutCount) held out · \(report.leakSetCount) leak set · \(report.boundaryCount) boundary")
        return lines.joined(separator:"\n")
    }
}
