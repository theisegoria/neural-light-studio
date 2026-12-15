import Baker
import Foundation
import LightRuntime
import simd

struct EndpointRefinement: Codable, Sendable {
    let fitCount, checkCount, passes, selectedPass: Int
    let beforeMSE, afterMSE: Double
}

struct EndpointBalance: Codable, Sendable {
    let passes, selectedPass: Int
    let beforeIndividualMSE, afterIndividualMSE, beforeMixMSE, afterMixMSE: Double
}

/// A validated, immutable pair. Reconstructing the second field is a load-time
/// operation. Sampling needs neither heap allocation nor a sparse lookup table.
struct DoorPatch: Sendable {
    let base: Field
    let prepared: Field
    let bytes: Data

    init(base: Field, bytes: Data, latentWeight: Float = 1) throws {
        var out = Data(count:base.bytes.count)
        let ok = out.withUnsafeMutableBytes { dst in
            base.bytes.withUnsafeBytes { src in
                bytes.withUnsafeBytes { patch in
                    nl_prepare_door(src.baseAddress,src.count,patch.baseAddress,patch.count,
                                    latentWeight,dst.baseAddress,dst.count)
                }
            }
        }
        guard ok == 1 else { throw StudioError("Invalid door patch, weight or mismatched closed field.") }
        self.base = base
        self.bytes = bytes
        prepared = try Field(out)
    }

    static func fit(base: Field, cells: Set<Int>, rows: [Float], epochs: Int) throws -> Self {
        let side = Int(base.bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset:8,as:UInt32.self) })
        let width = 6+3*base.layers
        let cellBytes = side*side*side/8
        guard cells.allSatisfy({ (0..<cellBytes*8).contains($0) }),
              rows.count % width == 0, rows.isEmpty == cells.isEmpty else {
            throw StudioError("Invalid training cells or irradiance rows.")
        }
        var output = base.bytes
        if !rows.isEmpty {
            let ok = output.withUnsafeMutableBytes { raw in
                nl_fit_grids(rows,Int32(rows.count/width),Int32(side),Int32(base.layers),Int32(epochs),
                             raw.baseAddress!.advanced(by:64).assumingMemoryBound(to:UInt8.self)) { _,_,_ in
                    Task.isCancelled ? 0 : 1
                }
            }
            guard ok == 1 else { throw CancellationError() }
        }
        return try pack(base:base,cells:cells,side:side,output:output)
    }

    /// Refinement sees only training rows, never the external endpoint study.
    func refined(cells:Set<Int>,rows:[Float],mask:UInt32,epochs:Int) throws -> (Self,EndpointRefinement?) {
        let width = 6+3*base.layers, count = rows.count/width
        guard count >= 5 else { return (self,nil) }
        let side = Int(prepared.bytes[8]), passes = min(18,2*epochs)
        var output = prepared.bytes
        var report = NLRefinement()
        let ok = base.bytes.withUnsafeBytes { original in
            output.withUnsafeMutableBytes { payload in
                nl_refine_grids_rgb(rows,Int32(count),Int32(side),Int32(base.layers),Int32(passes),mask,
                    original.baseAddress!.advanced(by:64).assumingMemoryBound(to:UInt8.self),
                    payload.baseAddress!.advanced(by:64).assumingMemoryBound(to:UInt8.self),&report) { _,_,_ in
                        Task.isCancelled ? 0 : 1
                    }
            }
        }
        try Task.checkCancellation()
        guard ok == 1 else { throw StudioError("Could not refine this lighting patch.") }
        let study = EndpointRefinement(fitCount:Int(report.fit_count),checkCount:Int(report.check_count),
            passes:passes,selectedPass:Int(report.selected_pass),beforeMSE:report.before_mse,afterMSE:report.after_mse)
        guard report.selected_pass != 0 else { return (self,study) }
        let result = try Self.pack(base:base,cells:cells,side:side,output:output)
        guard result.bytes.count <= bytes.count else { throw StudioError("Refinement exceeded the patch budget.") }
        return (result,study)
    }

    /// The first fit already determined which nodes and layers may change.
    /// Keep both that support and its receiver split for the unit-gain mix.
    func balanced(cells:Set<Int>,rows:[Float],mask:UInt32) throws -> (Self,EndpointBalance?) {
        let width = 6+3*base.layers
        guard rows.count.isMultiple(of:width), let count = Int32(exactly:rows.count/width) else {
            throw StudioError("Invalid lighting rows for endpoint balancing.")
        }
        let layers = Int32(base.layers), passes = nl_balance_passes(count,layers)
        guard passes > 0 && mask.nonzeroBitCount >= 2 else { return (self,nil) }
        let side = Int(prepared.bytes[8])
        var output = prepared.bytes, report = NLBalance()
        try Task.checkCancellation()
        let ok = base.bytes.withUnsafeBytes { original in
            output.withUnsafeMutableBytes { payload in
                nl_balance_grids_rgb(rows,count,Int32(side),layers,mask,
                    original.baseAddress!.advanced(by:64).assumingMemoryBound(to:UInt8.self),
                    payload.baseAddress!.advanced(by:64).assumingMemoryBound(to:UInt8.self),&report) { _,_,_ in
                        Task.isCancelled ? 0 : 1
                    }
            }
        }
        try Task.checkCancellation()
        guard ok == 1 else { throw StudioError("Could not balance this lighting patch.") }
        let values = report.individual
        let study = EndpointBalance(passes:Int(passes),selectedPass:Int(values.selected_pass),
            beforeIndividualMSE:values.before_mse,afterIndividualMSE:values.after_mse,
            beforeMixMSE:report.before_mix_mse,afterMixMSE:report.after_mix_mse)
        guard study.selectedPass > 0 else { return (self,study) }
        let result = try Self.pack(base:base,cells:cells,side:side,output:output)
        guard result.bytes.count <= bytes.count else { throw StudioError("Balancing exceeded the patch budget.") }
        return (result,study)
    }

    private static func pack(base:Field,cells:Set<Int>,side:Int,output:Data) throws -> Self {
        let nodes = Int(nl_grid_bytes(UInt32(side)))/8, cellBytes = side*side*side/8
        var payload = Data(count:cellBytes+(nodes+7)/8)
        let offset = 40+payload.count
        for c in cells { payload[c/8] |= 1 << (c%8) }
        var count = 0
        for i in 0..<nodes {
            let start = 64+i*8
            let range = start..<(start+8)
            if output[range] == base.bytes[range] { continue }
            payload[cellBytes+i/8] |= 1 << (i%8)
            payload.append(output[range])
            count += 1
        }
        let fields: [UInt32] = [0x31504c4e,1,base.bytes.withUnsafeBytes { nl_fingerprint($0.baseAddress,$0.count) },
                                UInt32(side),UInt32(base.layers),UInt32.max >> (32-base.layers),UInt32(cells.count),
                                UInt32(count),UInt32(offset),payload.withUnsafeBytes { nl_fingerprint($0.baseAddress,$0.count) }]
        return try Self(base:base,bytes:fields.withUnsafeBytes { Data($0) } + payload)
    }

    func active(_ p: V3) -> Bool {
        base.bytes.withUnsafeBytes { src in bytes.withUnsafeBytes { patch in
            withUnsafeBytes(of:p) { pos in
                nl_door_active(src.baseAddress,patch.baseAddress,pos.bindMemory(to:Float.self).baseAddress) == 1
            }
        }}
    }

    func decode(_ p: V3, _ n: V3, _ gains: [Float], _ weight: Float) -> V3 {
        precondition(gains.count == base.layers)
        var rgb = V3.zero
        base.bytes.withUnsafeBytes { src in prepared.bytes.withUnsafeBytes { endpoint in
            bytes.withUnsafeBytes { patch in
                withUnsafeBytes(of:p) { pos in withUnsafeBytes(of:n) { axis in
                    withUnsafeMutableBytes(of:&rgb) { dst in
                        nl_decode_door(src.baseAddress,endpoint.baseAddress,patch.baseAddress,weight,
                            pos.bindMemory(to:Float.self).baseAddress,axis.bindMemory(to:Float.self).baseAddress,
                            gains,dst.bindMemory(to:Float.self).baseAddress)
                    }
                }}
            }
        }}
        return rgb
    }
}

struct DoorReport: Codable, Sendable {
    struct Pose: Codable, Sendable {
        let degrees: Double
        let outputBlend, latentBlend, tracedBlend, closedOnly: ReferenceError
        let outputMilliseconds, latentMilliseconds, latentPrepareMilliseconds: Double
    }
    let group, base, variant: String
    let openDegrees: Double
    let noPatchReason: String?
    let closedFitMilliseconds, patchFitMilliseconds, dedicatedFitMilliseconds: Double
    let rays, epochs, patchEpochs, side, activeCells, heldOutCount, heldOutActive: Int
    let gains: [Float]
    let patchBytes, fieldBytes, preparedFieldBytes: Int
    let dedicatedOpenActive, patchedOpenActive: ReferenceError?
    let poses: [Pose]
}

public struct DoorBake: Sendable {
    let patch: DoorPatch
    let report: DoorReport
    let room: BakeScene
    let queries: [Triangle]
    let exposure: Float
    public var patchBytes: Int { report.patchBytes }
    public var fieldBytes: Int { patch.base.bytes.count }
    public var openError: Double? { report.patchedOpenActive?.relativeMSE }
    public var dedicatedError: Double? { report.dedicatedOpenActive?.relativeMSE }

    public init(_ project: Project, openDegrees: Double = 90) throws {
        guard (0...90).contains(openDegrees) else { throw StudioError("Use a door angle from 0 to 90 degrees.") }
        guard project.input == nil, project.lights == nil else {
            throw StudioError("Door relighting uses the built-in room and lamps.")
        }
        guard let level = Int(exactly:project["level"]), (2...4).contains(level),
              let layers = Int(exactly:project["layers"]), (1...32).contains(layers),
              let rays = Int(exactly:project["rays"]), (1...256).contains(rays),
              let epochs = Int(exactly:project["epochs"]), (1...50).contains(epochs) else {
            throw StudioError("Invalid door training settings.")
        }
        let room = try DoorStudy.room(), faces = try room.patches()
        let gains = Engine.gains(project), side = 1 << level, width = 6+3*layers
        let train = faces.indices.filter { $0%7 != 3 }, held = faces.indices.filter { $0%7 == 3 }
        func trace(_ angle: Double, _ indices: [Int]? = nil) throws -> [Float] {
            try CPUReference.sample(DoorStudy.variant(room,degrees:angle),faces,rays:rays,layers:layers,indices:indices)
        }
        let closed = try trace(0), opened = try trace(openDegrees)
        func cell(_ i: Int) -> Int {
            let p = faces[i].center*Float(side)
            func index(_ f: Float) -> Int { min(side-1,max(0,Int(f))) }
            return index(p.x)+side*(index(p.y)+side*index(p.z))
        }
        // Select using training rows only, independently of preview light gains.
        var active = Set<Int>()
        for i in train {
            for k in 0..<layers {
                let a = CPUReference.layer(closed,row:i,count:layers,light:k)
                let b = CPUReference.layer(opened,row:i,count:layers,light:k)
                if simd_distance(a,b) > 0.02*max(0.001,simd_length(a)) { active.insert(cell(i)); break }
            }
        }
        func rows(_ raw: [Float], _ indices: [Int]) -> [Float] {
            indices.flatMap { raw[($0*width)..<(($0+1)*width)] }
        }
        func fit(_ raw: [Float]) throws -> Field {
            try Field(scene:room,rows:rows(raw,train),side:side,layers:layers,epochs:epochs)
        }
        let closedStart = time()
        let base = try fit(closed)
        let closedFit = elapsed(closedStart)
        let patchStart = time()
        let patchEpochs = 2 * epochs
        let patch = try DoorPatch.fit(base:base,cells:active,rows:rows(opened,train.filter { active.contains(cell($0)) }),epochs:patchEpochs)
        let patchFit = elapsed(patchStart)
        let dedicatedStart = time()
        let dedicated = try fit(opened)
        let dedicatedFit = elapsed(dedicatedStart)
        func world(_ i: Int) -> V3 { room.origin+faces[i].center*room.extent }
        let inside = held.filter { patch.active(world($0)) }
        let expected = inside.map { CPUReference.mixed(opened,row:$0,gains:gains) }
        func compare(_ field: Field) -> ReferenceError? {
            guard !inside.isEmpty else { return nil }
            return ReferenceError(inside.map { field.decode(world($0),faces[$0].normal,gains) },reference:expected)
        }
        let a = held.map { CPUReference.mixed(closed,row:$0,gains:gains) }
        let b = held.map { CPUReference.mixed(opened,row:$0,gains:gains) }
        let fixed = held.map { base.decode(world($0),faces[$0].normal,gains) }
        var poses: [DoorReport.Pose] = []
        func time() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
        func elapsed(_ start: UInt64) -> Double { Double(time()-start)/1e6 }
        for fraction in [0.0,0.25,0.5,0.75,1] {
            let angle = fraction*openDegrees, w = Float(fraction)
            let raw = try trace(angle,held)
            let truth = held.indices.map { CPUReference.mixed(raw,row:$0,gains:gains) }
            let ideal = held.indices.map { a[$0]*(1-w)+b[$0]*w }
            let start = time()
            let mixed = held.map { patch.decode(world($0),faces[$0].normal,gains,w) }
            let outputTime = elapsed(start)
            let prep = time()
            let latent = try DoorPatch(base:base,bytes:patch.bytes,latentWeight:w)
            let prepTime = elapsed(prep)
            let single = time()
            let one = held.map { latent.decode(world($0),faces[$0].normal,gains,1) }
            let singleTime = elapsed(single)
            poses.append(.init(degrees:angle,outputBlend:ReferenceError(mixed,reference:truth),
                latentBlend:ReferenceError(one,reference:truth),tracedBlend:ReferenceError(ideal,reference:truth),
                closedOnly:ReferenceError(fixed,reference:truth),outputMilliseconds:outputTime,
                latentMilliseconds:singleTime,latentPrepareMilliseconds:prepTime))
        }
        report = DoorReport(group:"Door",base:"Closed",variant:"Open",openDegrees:openDegrees,
            noPatchReason:active.isEmpty ? "No training receiver crossed the per-layer 2% threshold." : nil,
            closedFitMilliseconds:closedFit,patchFitMilliseconds:patchFit,dedicatedFitMilliseconds:dedicatedFit,
            rays:rays,epochs:epochs,patchEpochs:active.isEmpty ? 0 : patchEpochs,side:side,
            activeCells:active.count,heldOutCount:held.count,heldOutActive:inside.count,gains:gains,
            patchBytes:active.isEmpty ? 0 : patch.bytes.count,fieldBytes:base.bytes.count,
            preparedFieldBytes:active.isEmpty ? 0 : patch.prepared.bytes.count,
            dedicatedOpenActive:compare(dedicated),patchedOpenActive:compare(patch.prepared),poses:poses)
        self.patch = patch
        self.room = room
        queries = faces
        exposure = exp2(Float(project["exposure"]))
    }

    public func preview(weight: Double, latent: Bool) throws -> Comparison {
        guard (0...1).contains(weight) else { throw StudioError("Use a door weight between zero and one.") }
        let scene = try DoorStudy.variant(room,degrees:weight*report.openDegrees)
        let field = try latent ? DoorPatch(base:patch.base,bytes:patch.bytes,latentWeight:Float(weight)) : patch
        var mesh = Mesh()
        func draw(_ f: Triangle, _ color: V3) {
            mesh.triangle((f.a-0.5)*1.86,(f.b-0.5)*1.86,(f.c-0.5)*1.86,color)
        }
        for face in queries {
            let p = room.origin+face.center*room.extent
            let rgb = field.decode(p,face.normal,report.gains,latent ? 1 : Float(weight))
            let lit = (rgb*exposure+0.032)*face.color
            draw(face,lit/(1+lit))
        }
        // The partition and moving leaf are occluders only, not training receivers.
        for face in scene.surfaces.dropFirst(room.surfaces.count) { draw(face,face.color*0.55) }
        return Comparison(surfaces:[mesh],results:[],extent:room.extent,count:queries.count,
                          boundaryCount:report.heldOutActive,sceneTriangles:scene.surfaces.count)
    }

    public func export(to url: URL) throws {
        let fm = FileManager.default
        guard !fm.fileExists(atPath:url.path) else { throw StudioError("Choose a new door export folder.") }
        let stage = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at:stage,withIntermediateDirectories:false)
        defer { try? fm.removeItem(at:stage) }
        try patch.base.bytes.write(to:stage.appendingPathComponent("Closed.nlight"))
        if report.patchBytes > 0 {
            try patch.bytes.write(to:stage.appendingPathComponent("Open.nlightpatch"))
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted,.sortedKeys]
        try encoder.encode(report).write(to:stage.appendingPathComponent("Door.json"))
        try Engine.exportDecoders(to:stage)
        try Task.checkCancellation()
        try fm.moveItem(at:stage,to:url)
    }

    static func query(_ args: [String]) throws -> String {
        let values = args.dropFirst(2).compactMap(Float.init)
        guard values.count == 7, values.allSatisfy(\.isFinite), (0...1).contains(values[0]) else { throw StudioError(Engine.help) }
        let dir = URL(fileURLWithPath:args[1])
        func read(_ name: String, _ limit: Int) throws -> Data {
            let url = dir.appendingPathComponent(name)
            guard let size = try url.resourceValues(forKeys:[.fileSizeKey]).fileSize, size <= limit else {
                throw StudioError("Door asset exceeds its size limit.")
            }
            return try Data(contentsOf:url)
        }
        let base = try Field(read("Closed.nlight",24<<20))
        let report = try JSONDecoder().decode(DoorReport.self,from:read("Door.json",1<<20))
        let n = V3(values[4],values[5],values[6])
        guard report.gains.count == base.layers, report.fieldBytes == base.bytes.count, report.gains.allSatisfy({ (0...3).contains($0) }),
              abs(simd_length(n)-1)<0.001 else { throw StudioError("Invalid lamp gains or non-unit normal.") }
        let p = V3(values[1],values[2],values[3])
        let rgb: V3
        if report.patchBytes == 0, report.activeCells == 0, report.noPatchReason != nil {
            rgb = base.decode(p,n,report.gains)
        } else {
            let bytes = try read("Open.nlightpatch",24<<20)
            guard report.patchBytes == bytes.count else { throw StudioError("Mismatched patch length.") }
            let patch = try DoorPatch(base:base,bytes:bytes)
            rgb = patch.decode(p,n,report.gains,values[0])
        }
        return "\(rgb.x) \(rgb.y) \(rgb.z)"
    }
}
