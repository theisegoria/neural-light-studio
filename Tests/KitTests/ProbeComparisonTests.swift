import Foundation
import LightRuntime
import Testing
import simd
@testable import StudioKit

private let probeRoot = URL(fileURLWithPath:#filePath).deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()

@Test func comparisonExportRequiresTheMeasuredProjectAndOptions() throws {
    let original = Project()
    var frame = try Engine.scenePreview(original, coverage:false)
    #expect(!frame.matches(original,mark:false,cpuReference:false,profileGPU:false))
    // Keep the previous result visible while the next request is pending.
    // Cancelling that request must not make the first result match new inputs.
    frame.request = .init(project:original,mark:false,cpuReference:true,profileGPU:false)
    #expect(frame.matches(original,mark:false,cpuReference:true,profileGPU:false))
    #expect(!frame.matches(original,mark:false,cpuReference:false,profileGPU:false))
    #expect(!frame.matches(original,mark:true,cpuReference:true,profileGPU:false))
    #expect(!frame.matches(original,mark:false,cpuReference:true,profileGPU:true))
    for setting in ["lamp0","height","exposure","rays"] {
        var edited = original
        edited[setting] = original[setting] + 0.25
        #expect(!frame.matches(edited,mark:false,cpuReference:true,profileGPU:false))
    }
    var imported = original
    imported.input = Data("another scene".utf8)
    #expect(!frame.matches(imported,mark:false,cpuReference:true,profileGPU:false))
}

@Test func comparisonCPUReferenceTracesOncePerBakeBeforeMixingGains() throws {
    let scene = try BakeScene(Project())
    let receivers = try Array(scene.patches().prefix(64))
    var calls = 0
    func trace() throws -> [Float] {
        calls += 1
        return try CPUReference.sample(scene,receivers,rays:8,layers:2)
    }
    let cache = ProbeCache()
    let rows = try cache.cpuReference(trace)
    for gains: [Float] in [[1,0], [0,1], [0.5,2], [0,0]] {
        let reused = try cache.cpuReference(trace)
        for i in receivers.indices {
            let expected = CPUReference.layer(rows,row:i,count:2,light:0) * gains[0]
                         + CPUReference.layer(rows,row:i,count:2,light:1) * gains[1]
            #expect(CPUReference.mixed(reused,row:i,gains:gains) == expected)
        }
    }
    #expect(calls == 1)
    let next = try ProbeCache().cpuReference(trace)
    #expect(next == rows && calls == 2)
}

@Test func comparisonCPUReferenceDiscardsFailedAndCancelledTraces() async throws {
    let cache = ProbeCache()
    #expect(throws: StudioError.self) {
        try cache.cpuReference { throw StudioError("Trace failed") }
    }
    let job = Task {
        try cache.cpuReference {
            withUnsafeCurrentTask { $0?.cancel() }
            return [1]
        }
    }
    await #expect(throws: CancellationError.self) { try await job.value }
    let replacement = try cache.cpuReference { [2] }
    #expect(replacement == [2])
}

@Test func matchedProbeBudgetsCoverEverySceneSetting() throws {
    for level in 2...4 {
        for layers in 1...32 {
            var p = Project()
            p["level"] = Double(level)
            p["layers"] = Double(layers)
            let budget = Engine.byteCount(p)
            for (bands,visibility) in [(4,false),(9,false),(9,true)] {
                let l = try PackedProbe.Layout(layers:layers,bands:bands,visibility:visibility,budget:budget)
                #expect(64+2*(l.count+l.wide) == budget)
                #expect(l.count == l.shape.x*l.shape.y*l.shape.z*(3*layers*bands+(visibility ? 3:0)))
                #expect(l.shape.max()-l.shape.min() <= 1)
                #expect(l.wide >= 0 && l.wide <= l.count)
            }
        }
    }
}

@Test func probeOcclusionUsesInteriorTrianglesAndRejectsSelfHits() throws {
    // At (.5,.5,.5) the stencil has eight equally weighted centres. A
    // vertical sheet at x=.55 blocks the four on the positive side.
    let color = V3(repeating:0.7)
    let sample = try Triangle([0.4,0.5,0.4],[0.5,0.5,0.7],[0.6,0.5,0.4],color)
    func sheet(_ x: Float) throws -> [Triangle] {
        [try Triangle([x,0,0],[x,1,0],[x,1,1],color), try Triangle([x,0,0],[x,1,1],[x,0,1],color)]
    }
    var scene = try BakeScene(Project())
    func cohort() throws -> [WallSample] {
        try ProbeStudy.wallSamples(scene,[sample],indices:[0],side:4)
    }
    scene.surfaces = [sample]
    #expect(try cohort().isEmpty)
    scene.surfaces += try sheet(0.8)
    #expect(try cohort().isEmpty)
    scene.surfaces += try sheet(0.55)
    let half = try #require(cohort().first)
    #expect(abs(half.blockedWeight-0.5)<0.00001)
    #expect(half.index==0 && half.positionMeters == V3(repeating:1))
    scene.surfaces += try sheet(0.45)
    #expect(try cohort().first?.blockedWeight == 1)
    #expect(throws:StudioError.self) { try ProbeStudy.wallSamples(scene,[sample],indices:[1],side:4) }
    #expect(try ProbeStudy.wallSamples(scene,[sample],indices:[],side:4).isEmpty)
}

@Test func probePackingPreservesFitAndChecksTheEntireFile() throws {
    var p = Project()
    p["rays"] = 8
    p["epochs"] = 1
    let b = try Bake(p), pack = try b.comparisons.get(b)
    let training = b.patches.indices.filter { !b.validation.contains($0) }
        .flatMap { i in b.rows[(12*i)..<(12*i+12)] }
    for (index,model) in pack.packed.enumerated() {
        let shape = SIMD3<Int>(model.dimensions)
        let expected = ProbeGrid(samples:training,layers:2,budget:b.field.bytes.count,visibility:index==1,
                                 order:index==2 ? 1:2,dimensions:shape)
        let copy = try PackedProbe(model.bytes)
        var peak: Float = 0
        for i in pack.held {
            let f = b.patches[i], gains: [Float] = [1.35,0.65]
            let baseline = expected.decode(f.center,f.normal,gains)
            let packed = copy.decode(b.scene.origin+b.scene.extent*f.center,f.normal,gains)
            peak = max(peak,simd_distance(baseline,packed))
        }
        print("Packed versus full precision, grid \(index): \(peak)")
        #expect(peak<0.005)
        for byte in [0,4,8,16,20,24,28,32,36,44,52,56,60,64,copy.bytes.count-1] {
            var damaged = copy.bytes
            damaged[byte] ^= 1
            #expect(throws:StudioError.self) { try PackedProbe(damaged) }
        }
        #expect(throws:StudioError.self) { try PackedProbe(copy.bytes.dropLast()) }
        for (offset,word) in [(8,UInt32.max),(24,0),(32,UInt32.max),(52,Float.nan.bitPattern),(64,Float.infinity.bitPattern)] {
            var damaged = model.bytes
            damaged.withUnsafeMutableBytes { buf in
                buf.storeBytes(of:word,toByteOffset:offset,as:UInt32.self)
                let hash = nl_probe_checksum(buf.baseAddress,buf.count)
                buf.storeBytes(of:hash,toByteOffset:60,as:UInt32.self)
            }
            #expect(throws:StudioError.self) { try PackedProbe(damaged) }
        }
    }
}

@Test func matchedProbesUseTheSameQueriesOnCPUAndMetal() throws {
    let source = try String(contentsOf:probeRoot.appendingPathComponent("Runtime/nlight_decode.metal"),encoding:.utf8)
    for layers in [1,2,8,32] {
        var p = Project()
        p["layers"] = Double(layers)
        p["rays"] = 8
        p["epochs"] = 1
        let bake = try Bake(p)
        let matches = try bake.comparisons.get(bake)
        let gains = (0..<layers).map { Float(($0+1)%5)*0.25 }
        for probe in matches.packed {
            let profile = try DecodeProfile.measure(bake,gains:gains,shader:source,width:49,height:31,repetitions:2,probe:probe)
            #expect(profile.uniqueSamples == bake.validation.count)
            #expect(profile.maxReferenceDistance<0.0001)
            #expect(profile.nanosecondsPerPoint>0)
            print("NLPG C99 / Metal · \(layers) layers · \(profile.uniqueSamples) samples · peak \(profile.maxReferenceDistance)")
        }
    }
}

@Test func matchedProbeReportTracksCurrentGainsAndGeometry() throws {
    var p = Project()
    p["rays"] = 8
    p["epochs"] = 1
    let plain = try Engine.comparison(p,retrain:false,mark:false,cpuReference:true) { _,_ in }
    let marked = try Engine.comparison(p,retrain:false,mark:true,cpuReference:true) { _,_ in }
    #expect(plain.matches(p,mark:false,cpuReference:true,profileGPU:false))
    #expect(marked.matches(p,mark:true,cpuReference:true,profileGPU:false))
    #expect(!plain.matches(p,mark:true,cpuReference:true,profileGPU:false))
    #expect(plain.heldOutCount==840 && !plain.wallSamples.isEmpty)
    #expect(plain.wallSamples.allSatisfy { $0.index%7==3 && $0.blockedWeight>0 && $0.blockedWeight<=1 })
    #expect(plain.wallSamples.count != plain.boundaryCount)
    try #require(marked.surfaces.count == 6)
    #expect(marked.surfaces[0].vertices.count > plain.surfaces[0].vertices.count)
    // Split projects the first method's triangles and reads both methods' colours by index.
    for surface in marked.surfaces.dropFirst() {
        let aligned = marked.surfaces[0].vertices.elementsEqual(surface.vertices) {
            $0.position == $1.position && $0.normal == $1.normal
        }
        #expect(aligned)
    }
    #expect(plain.results.map(\.leakSet) == marked.results.map(\.leakSet))
    #expect(plain.results.allSatisfy { $0.bytes == Engine.byteCount(p) && $0.leakSet != nil && $0.meanExcessLuminance != nil })
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    try marked.exportComparison(to:folder)
    for name in ["nlight_decoder.h", "nlight_decode.metal"] {
        let expected = try Data(contentsOf: probeRoot.appendingPathComponent("Runtime").appendingPathComponent(name))
        #expect(try Data(contentsOf: folder.appendingPathComponent(name)) == expected)
    }
    #expect(throws:StudioError.self) { try plain.exportComparison(to:folder) }
    let payload = try #require(marked.package)
    for (name,expected) in zip(payload.study.fileNames,payload.files) {
        let file = folder.appendingPathComponent(name)
        #expect(try Data(contentsOf:file)==expected)
        let rgb = try Engine.run(["decode",file.path,"1","0","1","0","1","0"])
        #expect(rgb.split(separator:" ").compactMap { Float($0) }.count==3)
    }
    p["warm"] = 0
    p["cool"] = 0
    let dark = try Engine.comparison(p,retrain:false,mark:false,render:false) { _,_ in }
    #expect(dark.results.allSatisfy { $0.leakSet==nil && $0.heldOut==nil && $0.meanExcessLuminance==0 })
    #expect(dark.wallSamples.map(\.index)==plain.wallSamples.map(\.index))
    #expect(dark.package?.files == payload.files)
    #expect(throws: StudioError.self) { try Engine.compareCommand(p,options:["--wrong"]) }
    #expect(throws: StudioError.self) { try Engine.compareCommand(p,options:["--cpu","--cpu"]) }
}

@Test func qualityReportRequiresComparableResults() throws {
    let rows = (1...4).map { StudioKit.Measurement(id:"Decoder \($0)",bytes:128,heldOut:0.125,boundary:nil,
                                                 microseconds:6,leakSet:nil,meanExcessLuminance:nil) }
    func summary(_ rows: [StudioKit.Measurement]) throws -> String {
        try ProbeReport(referenceTracer:"CPU",sampleCount:100,heldOutCount:15,boundaryCount:4,
                        leakSetCount:0,finestCells:8,gains:[1],fileNames:[],methods:rows,wallSamples:[]).qualitySummary()
    }
    let text = try summary(rows)
    #expect(text.contains("128 bytes per method") && text.contains("0.125 | — | — | 6 | — | —"))
    var unequal = rows
    unequal[1].bytes = 129
    #expect(throws:StudioError.self) { try summary(unequal) }
    #expect(throws:StudioError.self) { try summary(Array(repeating:rows[0],count:4)) }
}
