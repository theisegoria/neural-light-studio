import Foundation
import Metal
import simd
import Testing
@testable import StudioKit
import Baker
import LightRuntime

private let stateRoot = URL(fileURLWithPath:#filePath).deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()

private func stateExample(_ name:String = "Shutters") throws -> Project {
    try Project.read(Data(contentsOf:stateRoot.appendingPathComponent("Examples/\(name).nlightproject")))
}

@Test func stateAssignmentUsesActualMeshNodesAndCanBeUndone() throws {
    var p = try stateExample()
    let nodes = try p.meshNodes()
    #expect(nodes.map(\.name) == ["Stationary room","Door leaf","Shutter"])
    #expect(p.version == 3)
    let groups = try #require(p.stateGroups)
    let geometry = try StateGeometry(p)
    let pose = try geometry.scene([1,0,0,0])
    #expect(simd_distance(pose.surfaces[16].b,[0.9,0,0.3]) < 0.0001)
    #expect(pose.surfaces[18].b == geometry.source.surfaces[18].b)
    #expect(throws:StudioError.self) { try geometry.scene([1,0.5,0,0]) }
    p.stateGroups = nil
    #expect(p.version == 1)
    let initial = try p.encoded()
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
    defer { try? FileManager.default.removeItem(at:dir) }
    var history = try HistoryTimeline(data:initial,tool:Studio.cli)
    history.enable()
    let src = dir.appendingPathComponent("Prior.nlightproject"), dst = dir.appendingPathComponent("With.nlightproject")
    try history.encoded().write(to:src)
    let args = ["states",src.path,"--groups",stateRoot.appendingPathComponent("Examples/Shutters.json").path,"--out",dst.path]
    _ = try Engine.run(args)
    var after = try HistoryTimeline(data:Data(contentsOf:dst),tool:Studio.cli)
    #expect(after.projectId == history.projectId && after.cursor == 1)
    #expect(try Project.read(after.current).stateGroups == groups)
    try after.undo()
    #expect(after.current == initial)
    #expect(throws:(any Error).self) { try Engine.run(args) }
    var broken = groups
    broken[0].nodeIndices = [0,1]
    p.stateGroups = broken
    #expect(throws:StudioError.self) { try p.encoded() }
    broken[0].nodeIndices = [2]
    p.stateGroups = broken
    #expect(throws:StudioError.self) { try p.encoded() }
    broken[0].nodeIndices = [99]
    p.stateGroups = broken
    #expect(throws:StudioError.self) { try p.encoded() }
    broken = groups
    broken[0].variants[1].name = broken[0].variants[0].name
    p.stateGroups = broken
    #expect(throws:StudioError.self) { try p.encoded() }
    broken = groups
    broken[0].variants = Array(repeating:groups[0].variants[0],count:65)
    p.stateGroups = broken
    #expect(throws:StudioError.self) { try p.encoded() }
}

@Test func mirroredDoorPreservesItsFacingAsTheStateMoves() throws {
    // The unindexed door lies in x = 1. Reflecting across its own plane
    // changes the lit side without moving any of its vertices.
    var project = try stateExample()
    let original = try StateGeometry(project)
    let data = try #require(project.input)
    var doc = try #require(JSONSerialization.jsonObject(with:data) as? [String:Any])
    var nodes = try #require(doc["nodes"] as? [[String:Any]])
    nodes[1]["scale"] = [-1,1,1]
    nodes[1]["translation"] = [2,0,0]
    doc["nodes"] = nodes
    project.input = try JSONSerialization.data(withJSONObject:doc)
    let mirrored = try StateGeometry(Project.read(project.encoded()))
    #expect(mirrored.groupByNode == original.groupByNode)
    for weights: [Float] in [[0,0,0,0],[1,0,0,0],[0,0.5,0,0]] {
        let before = try original.scene(weights).surfaces
        let after = try mirrored.scene(weights).surfaces
        #expect(after.count == before.count && after.contains { $0.node == 1 })
        for (a,b) in zip(before,after) {
            #expect(a.node == b.node && a.color == b.color)
            #expect(simd_distance(a.center,b.center) < 1e-6)
            let expected = a.node == 1 ? -a.normal : a.normal
            #expect(simd_dot(expected,b.normal) > 0.9999)
        }
    }
}

@Test func stateFileRoundTripAndIntegrity() throws {
    let p = try stateExample(), bake = try GeometryBake(p), report = bake.report
    let field = bake.field, bytes = bake.bytes
    #expect(report.endpoints.count == 4 && report.poses.count == 15)
    #expect(report.endpoints.prefix(3).allSatisfy { $0.meetsProposedLimit == true && $0.patchBytes < report.baseBytes })
    #expect(report.endpoints[1].heldOutInBox > report.endpoints[1].heldOutActive)
    #expect(report.endpoints[1].heldOutInBox == report.heldOut)
    #expect(report.endpoints[1].boxFitted != nil && report.endpoints[1].boxDedicated != nil)
    #expect(report.endpoints[3].skipped != nil && report.endpoints[3].patchBytes == 0)
    #expect(bake.passesEndpointChecks && report.endpointIssues.isEmpty)
    #expect(bake.overlapCount > 0 && report.overlap?.ordered != nil)
    #expect(bake.bytes.count < bake.baseBytes*2)
    #expect(try GeometryBake(p,study:false).bytes == bytes)
    let base = try Field(Data(field.prepared.prefix(bake.baseBytes)))
    let g = report.lamps, n = V3(0,1,0)
    for pos: V3 in [[-0.01,0,0],[3,0,0],[0,0,3],[1,1,1]] {
        let expected = base.decode(pos,n,g)
        #expect(field.decode(pos,n,g,[0,0,0,1]) == expected)
        #expect(field.decode(pos,n,g,[0,0,0,0]) == expected)
        if pos != V3(1,1,1) { #expect(field.decode(pos,n,g,[1,0,1,0]) == expected) }
    }
    let start = bake.baseBytes, offset = Int(bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset:start+8,as:UInt32.self) })
    let decoder = 64+Int(bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset:32,as:UInt32.self) })
    for row in 1...4 {
        let index = row*start+decoder
        #expect(field.prepared[index..<(row+1)*start] == field.prepared[decoder..<start])
    }
    for index in [0,4,8,12,40,44,48,52,56,60,98,decoder,start,start+8,start+16,start+44,start+50,offset,offset+40,bytes.count-1] {
        var corrupt = bytes
        corrupt[index] ^= 1
        #expect(throws:StudioError.self) { try Field(corrupt) }
    }
    // Repair the outer checksum so range and structural checks are exercised separately.
    for index in [0,4,8,12,20,44,112,144,144+4,144+48] {
        var corrupt = bytes
        corrupt[start+index] = 255
        let fingerprint = corrupt.withUnsafeBytes { nl_fingerprint($0.baseAddress!.advanced(by:start),$0.count-start) }
        withUnsafeBytes(of:fingerprint) { corrupt.replaceSubrange(60..<64,with:$0) }
        #expect(throws:StudioError.self) { try Field(corrupt) }
    }
    #expect(throws:StudioError.self) { try StateField(Data(bytes.dropLast())) }
    #expect(throws:StudioError.self) { try field.checked([1,0.1,1,0]) }
    #expect(throws:StudioError.self) { try field.checked([.nan,0,1,0]) }
    #expect(throws:StudioError.self) { try field.checked([0]) }
    #expect(throws:StudioError.self) { try StateField(base.bytes) }
    print("Variant file · \(bytes.count) B · \(bake.overlapCount) shared samples · \(report.poses.count) comparisons")
}

@Test func stateShaderMatchesCForOverlapsAndNoOps() throws {
    try compareStateShader("Shutters",selections:[
        [0,0,0,0],[1,0,0,0],[0,0.35,0,0],[0,0,0,1],[1,0,1,0],[0.21,0,0.68,0],
        [0,1,1,0],[0,0.5,0.5,0],[0.5,0,0,0]
    ])
}

@Test func stateShaderMatchesCForThreeGroups() throws {
    try compareStateShader("Screen",selections:[
        [0,0,0,0],[1,0,0,0],[0,0.35,0,0],[1,1,0,0],[0.3,0,0.6,0],
        [1,1,0,1],[1,0,1,1],[0.5,0.5,0,0.5],[0.25,0,0.75,0.5],[0.7,0.1,0,0.4]
    ])
}

@Test func conditionedStateShaderMatchesCAtEndpointsAndBetweenPoses() throws {
    try compareStateShader("Screen",selections:[
        [0,0,0,0],[0,1,0,0],[1,0,0,0],[0,0,1,0],[0,0,0,1],
        [0.25,0.5,0,0.75],[1,0,1,1],[1,1,0,1]
    ],condition:true)
}

@Test func jointStateShaderMatchesCWithTwoAndThreeGroups() throws {
    try compareStateShader("Shutters",selections:[
        [0,0,0,0],[1,0,0,0],[0,0.37,0.66,0],[0.18,0,0.73,0],[1,0,1,0]
    ],joint:true)
    try compareStateShader("Screen",selections:[
        [0,0,0,0],[0,1,0,0],[0.4,0.3,0,0.65],[0.2,0,0.95,0.99],[1,1,0,1],[1,0,1,1]
    ],condition:true,joint:true)
}

private func compareStateShader(_ name:String,selections:[[Float]],condition:Bool = false,joint:Bool = false) throws {
    let p = try stateExample(name)
    let bake = try GeometryBake(p,study:false,corrections:true,conditionDecoder:condition,jointCorrections:joint)
    if condition { try #require(bake.decoderPose != nil) }
    let extra = try #require(bake.correctionBytes)
    let gpu = try #require(MTLCreateSystemDefaultDevice())
    let source = stateRoot.appendingPathComponent("Runtime/nlight_decode.metal")
    let library = try gpu.makeLibrary(source:String(contentsOf:source,encoding:.utf8),options:nil)
    let fn = try #require(library.makeFunction(name:"decodeStateSamples"))
    let original = try gpu.makeComputePipelineState(function:fn)
    let corrected = try gpu.makeComputePipelineState(function:#require(library.makeFunction(name:"decodeCorrectedStateSamples")))
    let queue = try #require(gpu.makeCommandQueue())
    let room = bake.geometry.source, faces = bake.geometry.queries
    var inputs = faces.indices.filter { $0%7 == 3 }.flatMap { i in
        [room.origin+faces[i].center*room.extent,faces[i].normal]
    }
    inputs += [V3(1,1,1),V3(0,1,0),V3(2,0,2),V3(-1,0,0),V3(-0.001,0,0),V3(0,1,0)]
    let count = inputs.count/2, gains: [Float] = [0.7,1.3]
    func buffer(_ data: Data) throws -> MTLBuffer {
        try #require(data.withUnsafeBytes { gpu.makeBuffer(bytes:$0.baseAddress!,length:$0.count) })
    }
    let companion = try buffer(extra), file = try buffer(bake.bytes), points = try buffer(inputs.withUnsafeBytes { Data($0) })
    let output = try #require(gpu.makeBuffer(length:count*MemoryLayout<V3>.stride,options:.storageModeShared))
    var peak: Float = 0
    for selection in selections {
        for mode in 0..<3 {
            let latent = mode == 1, correctedMode = mode == 2
            let kernel = correctedMode ? corrected : original
            let state = try latent ? StateField(bake.bytes,latent:selection) : bake.field
            let weights: [Float] = latent ? selection.map { $0 > 0 ? 1 : 0 } : selection
            let endpoints = try buffer(state.prepared)
            let command = try #require(queue.makeCommandBuffer())
            let enc = try #require(command.makeComputeCommandEncoder())
            enc.setComputePipelineState(kernel)
            enc.setBuffer(file,offset:0,index:0)
            enc.setBuffer(points,offset:0,index:1)
            gains.withUnsafeBytes { enc.setBytes($0.baseAddress!,length:$0.count,index:2) }
            enc.setBuffer(output,offset:0,index:3)
            enc.setBuffer(endpoints,offset:0,index:4)
            weights.withUnsafeBytes { enc.setBytes($0.baseAddress!,length:$0.count,index:5) }
            if correctedMode { enc.setBuffer(companion,offset:0,index:6) }
            enc.dispatchThreads(MTLSize(width:count,height:1,depth:1),
                                threadsPerThreadgroup:MTLSize(width:kernel.threadExecutionWidth,height:1,depth:1))
            enc.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            try #require(command.status == .completed)
            let result = output.contents().assumingMemoryBound(to:V3.self)
            for i in 0..<count {
                let expected = state.decode(inputs[2*i],inputs[2*i+1],gains,weights,corrections:correctedMode ? extra : nil)
                let d = simd_distance(expected,result[i])
                try #require(d.isFinite)
                peak = max(peak,d)
            }
        }
    }
    let mode = (condition ? " conditioned" : "") + (joint ? " joint" : "")
    print("\(name)\(mode) C99 / Metal · \(count*selections.count*3) samples · peak RGB distance \(peak)")
    #expect(peak < 0.0001)
}

@Test func calibratedStateFieldIsOptionalBoundedAndModelSpecific() throws {
    let project = try stateExample()
    let bake = try GeometryBake(project,corrections:true)
    let extra = try #require(bake.correctionBytes)
    let study = try #require(bake.report.corrections)
    let state = bake.field
    #expect(extra[4] == 1 && bake.correctionVersion == 1)
    #expect(study.rows.allSatisfy { $0.third == nil })
    #expect(extra.count <= bake.baseBytes/4 && bake.bytes.count+extra.count < 2*bake.baseBytes)
    #expect(study.rows.count == 5 && study.checks.count == 44)
    #expect(study.rows.allSatisfy { $0.trainingReceivers <= 2688 && $0.first != 3 && $0.second != 3 })
    #expect(study.heldOut == 448)
    #expect(study.checks.allSatisfy { $0.worsenedReceivers <= $0.receivers })
    let edges = study.checks.filter { $0.first == $0.second && $0.firstWeight == 1 }
    #expect(edges.count == 3 && edges.allSatisfy { $0.worsenedReceivers == 0 && $0.ordered.relativeMSE == $0.corrected.relativeMSE })
    let pairs = study.checks.filter { $0.first != $0.second }
    #expect(pairs.count == 32 && pairs.contains { $0.worsenedReceivers > 0 })
    let open = try #require(pairs.first { $0.first == 0 && $0.firstWeight == 1 && $0.secondWeight == 1 })
    #expect(open.receivers == 448)
    #expect(try #require(open.corrected.relativeMSE) < 0.5 * #require(open.ordered.relativeMSE))
    let mid = try #require(study.checks.first { $0.first == 0 && $0.second == 0 && $0.firstWeight == 0.5 })
    #expect(try #require(mid.corrected.relativeMSE) < #require(mid.ordered.relativeMSE))
    // Regeneration without validation samples must produce identical trained bytes.
    let plain = try GeometryBake(project,study:false,corrections:true)
    #expect(plain.bytes == bake.bytes && plain.correctionBytes == extra)
    #expect(plain.report.corrections?.checks.isEmpty == true)
    for index in [0,4,8,12,16,20,24,28,32,36,40,44,48,extra.count-1] {
        var invalid = extra
        invalid[index] ^= 1
        #expect(throws:StudioError.self) { try state.validateCorrections(invalid) }
    }
    for (offset,value) in [(32,3),(36,1),(40,97),(47,255),(48,96),(49,128),(55,0)] {
        var invalid = extra
        invalid[offset] = UInt8(value)
        let digest = invalid.withUnsafeBytes { nl_fingerprint($0.baseAddress!.advanced(by:32),$0.count-32) }
        withUnsafeBytes(of:digest) { invalid.replaceSubrange(24..<28,with:$0) }
        #expect(throws:StudioError.self) { try state.validateCorrections(invalid) }
    }
    for size in [0,31,32,48,extra.count-1] {
        #expect(throws:StudioError.self) { try state.validateCorrections(Data(extra.prefix(size))) }
    }
    let gains:[Float] = [0.7,1.4]
    let overlap:[Float] = [1,0,1,0], normal = V3(0,1,0)
    for x:V3 in [[-0.01,0,0],[3,0,0],[0,0,3],[0.7,0,1]] {
        let weights:[[Float]] = [[0,0,0,0],[1,0,0,0],[0,1,0,0],[0,0,1,0],[0,0,0,1]]
        for w in weights + (x.x == 0.7 ? [] : [overlap]) {
            #expect(state.decode(x,normal,gains,w,corrections:extra) == state.decode(x,normal,gains,w))
        }
        let left = state.decode(x,normal,[1,0],overlap,corrections:extra)
        let right = state.decode(x,normal,[0,1],overlap,corrections:extra)
        let mixed = state.decode(x,normal,gains,overlap,corrections:extra)
        #expect(simd_distance(left*gains[0]+right*gains[1],mixed) <= 1e-6)
    }
    #expect(throws:StudioError.self) { try bake.preview(weights:overlap,latent:true,corrected:true) }
    let original = try bake.preview(weights:overlap)
    let improved = try bake.preview(weights:overlap,corrected:true)
    #expect(original.surfaces[0].vertices.map(\.color) != improved.surfaces[0].vertices.map(\.color))
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try bake.export(to:directory)
    defer { try? FileManager.default.removeItem(at:directory) }
    let file = directory.appendingPathComponent("States.nlight")
    let companion = directory.appendingPathComponent("States.nlrc")
    #expect(try Data(contentsOf:file) == bake.bytes)
    #expect(try Data(contentsOf:companion) == extra)
    let args = ["state-decode",file.path,"1,0,1,0","0.7","0","1","0","1","0"]
    let base = try Engine.run(args)
    let corrected = try Engine.run(args+["--corrections",companion.path])
    #expect(base != corrected)
    #expect(throws:StudioError.self) { try Engine.run(args+["--corrections",file.path]) }
    #expect(throws:StudioError.self) { try Engine.run(args+["--latent","--corrections",companion.path]) }
}

@Test func tripleCorrectionsReportHeldOutPosesAndReplayTheSameField() throws {
    let project = try stateExample("Screen")
    #expect(try project.meshNodes().map(\.name) == ["Stationary room","Door leaf","Shutter","Sliding screen"])
    let bake = try GeometryBake(project,corrections:true)
    let extra = try #require(bake.correctionBytes)
    let study = try #require(bake.report.corrections)
    #expect(bake.correctionVersion == 2 && extra[4] == 2)
    #expect(study.rows.count == 10 && study.candidateCount == 11)
    #expect(study.rows.map(\.bytes).reduce(32,+) == extra.count)
    #expect(extra.count <= min(65536,bake.baseBytes/4))
    #expect(study.rows.filter { $0.third != nil }.count == 2)
    let checks = study.checks.filter { $0.third != nil }
    #expect(checks.count == 128 && checks.allSatisfy { $0.receivers > 0 && $0.receivers <= study.heldOut })
    #expect(checks.contains { $0.worsenedReceivers > 0 })
    let triples = bake.measuredOverlaps.filter { $0.weights.filter { $0 > 0 }.count == 3 }
    #expect(triples.map(\.weights) == [[1,1,0,1],[1,0,1,1]])
    for pose in triples {
        #expect(try #require(pose.correctedMSE) < #require(pose.orderedMSE))
        #expect(pose.worsened > 0 && pose.worsened <= pose.receivers)
        let plain = try bake.preview(weights:pose.weights)
        let fitted = try bake.preview(weights:pose.weights,corrected:true)
        #expect(plain.surfaces[0].vertices.map(\.color) != fitted.surfaces[0].vertices.map(\.color))
    }
    // Held-out pose sweeps run after fitting. No observations may leak into the stored residuals.
    let trainOnly = try GeometryBake(project,study:false,corrections:true)
    #expect(trainOnly.correctionBytes == extra && trainOnly.bytes == bake.bytes)
    #expect(trainOnly.measuredOverlaps.isEmpty)
    let without = try GeometryBake(project,study:false)
    #expect(without.bytes == bake.bytes && without.correctionBytes == nil)
    let scene = bake.geometry.source, faces = bake.geometry.queries
    let gains:[Float] = [0.6,1.4]
    for id in stride(from:3,to:faces.count,by:49) {
        let p = scene.origin + faces[id].center*scene.extent, n = faces[id].normal
        func sample(_ w:[Float],_ mix:[Float]) -> V3 { bake.field.decode(p,n,mix,w,corrections:extra) }
        let w:[Float] = [0.7,0.45,0,0.6]
        let mix = sample(w,[1,0])*gains[0]+sample(w,[0,1])*gains[1]
        #expect(simd_distance(sample(w,gains),mix) <= 1e-6)
        for index in [0,1,3] {
            var pair = w
            pair[index] = 0
            var almostPair = pair
            almostPair[index] = 1e-7
            #expect(simd_distance(sample(pair,gains),sample(almostPair,gains)) < 1e-5)
        }
        #expect(sample([0,1,0,0],gains) == bake.field.decode(p,n,gains,[0,1,0,0]))
    }
    let outside = V3(-0.1,0,0), n = V3(0,1,0), w:[Float] = [1,1,0,1]
    #expect(bake.field.decode(outside,n,gains,w,corrections:extra) == bake.field.decode(outside,n,gains,w))
    let out = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try bake.export(to:out)
    defer { try? FileManager.default.removeItem(at:out) }
    let model = out.appendingPathComponent("States.nlight"), companion = out.appendingPathComponent("States.nlrc")
    let args = ["state-decode",model.path,"1,1,0,1","0.7","0","1","0","1","0"]
    let rgb = try Engine.run(args+["--corrections",companion.path])
    let expected = bake.field.decode([0.7,0,1],n,[1,1],w,corrections:extra)
    #expect(rgb.split(separator:" ").compactMap { Float($0) } == [expected.x,expected.y,expected.z])
    #expect(try Engine.run(args) != rgb)
    let report = try JSONDecoder().decode(GeometryStudy.self,from:Data(contentsOf:out.appendingPathComponent("Report.json")))
    #expect(report.corrections?.version == 2 && report.corrections?.checks.count == 208)
}

@Test func tripleCorrectionsRejectMalformedRowsAndHandleAbsentPatches() throws {
    var p = try stateExample("Screen")
    p["rays"] = 8
    p["epochs"] = 1
    let bake = try GeometryBake(p,study:false,corrections:true)
    let extra = try #require(bake.correctionBytes)
    let first = try #require(bake.report.corrections?.rows.first)
    #expect(first.third == 3)
    func repaired(_ invalid: Data) -> Data {
        var data = invalid
        let digest = data.withUnsafeBytes { nl_fingerprint($0.baseAddress!.advanced(by:32),$0.count-32) }
        withUnsafeBytes(of:digest) { data.replaceSubrange(24..<28,with:$0) }
        return data
    }
    // Recompute the payload hash so bounds and tuple checks are exercised, including
    // two variants of the same shutter and a duplicate of the first correction.
    for (offset,value) in [(4,1),(4,3),(12,11),(32,1),(36,0),(40,2),(40,4),(44,193),
                           (51,255),(52,192),(53,128),(32+first.bytes+4,1)] {
        var invalid = extra
        invalid[offset] = UInt8(value)
        #expect(throws:StudioError.self) { try bake.field.validateCorrections(repaired(invalid)) }
    }
    for size in [32,48,51,52,extra.count-1] {
        var cut = Data(extra.prefix(size))
        withUnsafeBytes(of:UInt32(size)) { cut.replaceSubrange(20..<24,with:$0) }
        #expect(throws:StudioError.self) { try bake.field.validateCorrections(repaired(cut)) }
    }
    var groups = try #require(p.stateGroups)
    groups[2].variants[0].offsetMeters = .zero
    p.stateGroups = groups
    let noOp = try GeometryBake(p,study:false,corrections:true)
    #expect(noOp.patchSizes[3] == 0 && noOp.correctionVersion == 1)
    #expect(throws:StudioError.self) { try noOp.field.validateCorrections(extra) }
}

@Test func tripleCorrectionsKeepByteLimitsWithThirtyTwoLampsAndFourGroups() throws {
    var p = try stateExample("Screen")
    p["level"] = 2
    p["layers"] = 32
    p["rays"] = 4
    p["epochs"] = 1
    let source = try #require(p.input)
    var scene = try #require(JSONSerialization.jsonObject(with:source) as? [String:Any])
    var nodes = try #require(scene["nodes"] as? [[String:Any]])
    nodes.append(["mesh":1,"translation":[0.73,0,0.23],"name":"Second screen"])
    scene["nodes"] = nodes
    scene["scenes"] = [["nodes":[0,1,2,3,4]]]
    p.input = try JSONSerialization.data(withJSONObject:scene)
    p.stateGroups?.append(.init(name:"Second screen",base:"Parked",nodeIndices:[4],pivotMeters:.zero,
                               variants:[.init(name:"Moved",offsetMeters:[0,0,-0.7])]))
    let bake = try GeometryBake(p,study:false,corrections:true)
    let extra = try #require(bake.correctionBytes)
    #expect(bake.correctionVersion == 2 && extra.count <= bake.baseBytes/4)
    #expect(bake.patchSizes.allSatisfy { $0 > 0 })
    let gains = [Float](repeating:1,count:32)
    let active:[Float] = [0.5,1,0,0.25,1]
    let ids = stride(from:3,to:bake.geometry.queries.count,by:49)
    for i in ids {
        let f = bake.geometry.queries[i], room = bake.geometry.source
        let p = room.origin+f.center*room.extent
        #expect(bake.field.decode(p,f.normal,gains,active,corrections:extra) == bake.field.decode(p,f.normal,gains,active))
    }
}

@Test func endpointRefinementKeepsTrainingIndependentAndGridStorageBounded() throws {
    let project = try stateExample("Screen")
    let baseline = try GeometryBake(project,study:false)
    let trained = try GeometryBake(project,study:false,refineEndpoints:true)
    let measured = try GeometryBake(project,refineEndpoints:true)
    #expect(trained.bytes == measured.bytes)
    #expect(measured.bytes.count <= baseline.bytes.count)
    #expect(measured.endpointComparisons.count == 4 && trained.endpointComparisons.isEmpty)
    #expect(baseline.report.endpoints.allSatisfy { $0.refinement == nil && $0.boxUnrefined == nil })
    let header = measured.baseBytes
    let offset = 64 + Int(measured.bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset:32,as:UInt32.self) })
    #expect(measured.field.prepared.prefix(header) == baseline.field.prepared.prefix(header))
    for (i,row) in measured.report.endpoints.enumerated() {
        let stats = try #require(row.refinement)
        #expect(stats.checkCount == (stats.fitCount+stats.checkCount+4)/5)
        #expect(stats.fitCount+stats.checkCount <= measured.geometry.queries.count-measured.report.heldOut)
        #expect(stats.beforeMSE.isFinite && stats.afterMSE <= stats.beforeMSE)
        #expect((0...stats.passes).contains(stats.selectedPass) && stats.passes <= 18)
        #expect((stats.beforeMSE == stats.afterMSE) == (stats.selectedPass == 0))
        #expect(row.patchBytes <= baseline.patchSizes[i] && row.boxUnrefined != nil)
        let actual = try #require(row.boxFitted?.relativeMSE)
        let independent = try #require(row.boxDedicated?.relativeMSE)
        #expect(row.meetsProposedLimit == (actual <= 1.1*independent))
        let start = (i+1)*header
        #expect(measured.field.prepared[start+offset..<start+header] == baseline.field.prepared[offset..<header])
        for node in stride(from:64,to:offset,by:8) {
            let sample = (start+node)..<(start+node+8)
            if baseline.field.prepared[sample] == baseline.field.prepared[node..<node+8] {
                #expect(measured.field.prepared[sample] == baseline.field.prepared[sample])
            }
        }
    }
}

@Test func endpointRefinementKeepsNoOpsAndRejectsDuplicateFlags() throws {
    var project = try stateExample()
    project["epochs"] = 1
    project["rays"] = 8
    project["level"] = 2
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false)
    defer { try? FileManager.default.removeItem(at:directory) }
    let file = directory.appendingPathComponent("Source.nlightproject"), out = directory.appendingPathComponent("States")
    try project.encoded().write(to:file)
    let args = ["state-bake",file.path,"--out",out.path,"--refine-endpoints"]
    #expect(throws:StudioError.self) { try Engine.run(args+["--refine-endpoints"]) }
    #expect(throws:StudioError.self) { try Engine.run(args+["--unknown"]) }
    #expect(throws:StudioError.self) { try Engine.run(args+["--balance-endpoints"]) }
    let balance = Array(args.dropLast())+["--balance-endpoints"]
    #expect(throws:StudioError.self) { try Engine.run(balance+["--balance-endpoints"]) }
    #expect(throws:StudioError.self) { try Engine.run(balance+["--condition-decoder"]) }
    #expect(throws:StudioError.self) { try Engine.run(args+["--condition-decoder"]) }
    #expect(throws:StudioError.self) { try Engine.run(Array(args.dropLast())+["--condition-decoder","--condition-decoder"]) }
    #expect(!FileManager.default.fileExists(atPath:out.path))
    let result = try Engine.run(args+["--corrections"])
    #expect(result.contains("box relative MSE"))
    let bake = try GeometryBake(project,study:false,corrections:true,refineEndpoints:true)
    #expect(bake.report.endpoints[3].refinement == nil && bake.patchSizes[3] == 0)
    #expect(try Data(contentsOf:out.appendingPathComponent("States.nlight")) == bake.bytes)
    #expect(try Data(contentsOf:out.appendingPathComponent("States.nlrc")) == bake.correctionBytes)
}

@Test func decoderConditioningRanksOnlyTrainingRowsAndSharesOneFrozenDecoder() throws {
    var project = try stateExample("Screen")
    project["epochs"] = 1
    project["rays"] = 8
    project["level"] = 2
    let measured = try GeometryBake(project,conditionDecoder:true)
    let study = try #require(measured.report.conditioning)
    let geometry = measured.geometry
    let indices = geometry.queries.indices.filter { $0%7 != 3 }
    #expect(study.trainingReceivers == indices.count)
    #expect(measured.baseFittedMSE != nil && measured.baseDedicatedMSE != nil)
    let zero = [Float](repeating:0,count:measured.endpointNames.count)
    func trace(_ weights:[Float]) throws -> [Float] {
        try CPUReference.sample(geometry.scene(weights),geometry.queries,rays:8,layers:2,indices:indices)
    }
    let base = try trace(zero)
    let expected = try zero.indices.map { slot in
        var pose = zero
        pose[slot] = 1
        let raw = try trace(pose)
        var sum = 0.0
        for i in raw.indices where i%12 >= 6 {
            let delta = Double(raw[i]) - Double(base[i])
            sum += delta * delta
        }
        return sum
    }
    #expect(expected.count == study.squaredChanges.count)
    for (actual,target) in zip(study.squaredChanges,expected) {
        #expect(abs(actual-target) < 1e-5*max(target,1))
    }
    #expect(study.selectedRow == expected.firstIndex(of:expected.max()!))
    #expect(measured.decoderPose == measured.endpointNames[1])
    let data = measured.field.prepared, size = measured.baseBytes
    let weights = 64+Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset:32,as:UInt32.self) })
    for slot in zero.indices {
        let start = (slot+1)*size
        #expect(data[(start+weights)..<(start+size)] == data[weights..<size])
    }
    project["warm"] = 2
    project["cool"] = 0
    let unmeasured = try GeometryBake(project,study:false,conditionDecoder:true)
    #expect(unmeasured.bytes == measured.bytes)
    #expect(unmeasured.baseFittedMSE == nil && unmeasured.baseMeetsTarget == nil)
    #expect(!unmeasured.passesEndpointChecks)
    #expect(unmeasured.report.endpointIssues.contains("Base has no endpoint error measurement."))
    #expect(unmeasured.decoderPose == measured.decoderPose)
}

@Test func strictEndpointExportKeepsUnmeasuredPosesOutOfTheDestination() throws {
    var p = try stateExample("Screen")
    p["epochs"] = 1
    p["level"] = 2
    p["rays"] = 8
    p["warm"] = 0
    p["cool"] = 0
    for i in 0..<Int(p["layers"]) { p.values["lamp\(i)"] = 0 }
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: dir) }
    let project = dir.appendingPathComponent("Dark.nlightproject")
    try p.encoded().write(to: project)
    let output = dir.appendingPathComponent("States")
    let args = ["state-bake", project.path, "--out", output.path, "--condition-decoder", "--require-endpoints"]
    for badPath in ["", "--require-endpoints", "--condition-decoder"] {
        do {
            _ = try Engine.run(["state-bake", project.path, "--out", badPath])
            Issue.record("Accepted an option as an output path.")
        } catch let error as StudioError {
            #expect(error.message == "Choose a new lighting states folder after --out.")
        }
    }
    #expect(throws: StudioError.self) { try Engine.run(args + ["--require-endpoints"]) }
    do {
        _ = try Engine.run(args)
        Issue.record("The unmeasured bake was exported.")
    } catch let error as StudioError {
        #expect(error.message.contains("Base has no endpoint error measurement."))
        #expect(error.message.contains("Shutter / Raised"))
    }
    #expect(try fm.contentsOfDirectory(atPath: dir.path) == [project.lastPathComponent])
}

@Test func decoderConditioningPreservesTheOrdinaryFieldForIdleGroups() throws {
    var project = try stateExample("Shutters")
    project["epochs"] = 1
    project["rays"] = 4
    project["level"] = 2
    var groups = try #require(project.stateGroups)
    for i in groups.indices { groups[i].variants = [LightVariant(name:"Idle")] }
    project.stateGroups = groups
    let original = try GeometryBake(project)
    let conditioned = try GeometryBake(project,conditionDecoder:true)
    #expect(original.report.conditioning == nil && original.bytes == conditioned.bytes)
    #expect(conditioned.decoderPose == nil && conditioned.patchSizes.allSatisfy { $0 == 0 })
    #expect(conditioned.requestedConditioning && !original.requestedConditioning)
    #expect(conditioned.baseFittedMSE == conditioned.baseDedicatedMSE)
    #expect(conditioned.report.conditioning?.squaredChanges == [0,0])
}

@Test func decoderConditioningCLIReportsTheSelectedPoseAndCompanionSeparately() throws {
    var project = try stateExample("Screen")
    project["epochs"] = 1
    project["rays"] = 8
    project["level"] = 2
    #expect(throws:StudioError.self) { try GeometryBake(project,balanceEndpoints:true,conditionDecoder:true) }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false)
    defer { try? FileManager.default.removeItem(at:directory) }
    let file = directory.appendingPathComponent("Scene.nlightproject")
    let out = directory.appendingPathComponent("Export")
    try project.encoded().write(to:file)
    let result = try Engine.run(["state-bake",file.path,"--out",out.path,"--condition-decoder","--corrections"])
    let lines = result.split(separator:"\n")
    let report = try JSONDecoder().decode(GeometryStudy.self,from:Data(contentsOf:out.appendingPathComponent("Report.json")))
    let conditioning = try #require(report.conditioning)
    let selected = try #require(conditioning.selectedRow)
    let row = report.endpoints[selected]
    let companion = try Data(contentsOf:out.appendingPathComponent("States.nlrc"))
    let field = try Data(contentsOf:out.appendingPathComponent("States.nlight"))
    try #require(lines.count >= 2)
    #expect(lines[0].contains("\(field.count) bytes + \(companion.count) B corrections"))
    #expect(lines[1].hasPrefix("Decoder pose · \(row.group) / \(row.variant) · base relative MSE"))
    #expect(!lines[1].contains("corrections"))
    #expect(conditioning.meetsProposedLimit != nil)
    let earlier = try GeometryBake(project,study:false,corrections:true,conditionDecoder:true)
    #expect(earlier.bytes == field && earlier.correctionBytes == companion)
}

@Test func endpointBalanceChecksBudgetAndLayerMaskBeforeFitting() {
    #expect(nl_balance_passes(25,2) == 32)
    #expect(nl_balance_passes(24,2) == 0)
    #expect(nl_balance_passes(128,1) == 0)
    #expect(nl_balance_passes(8192,32) == 1)
    #expect(nl_balance_passes(8193,32) == 0)
    #expect(nl_balance_passes(.max,.max) == 0)
    for layers:Int32 in [2,3,8,16,32] {
        for count:Int32 in [25,999,8192,65000] {
            let n = nl_balance_passes(count,layers)
            #expect((0...32).contains(n) && n*layers*count <= 262144)
        }
    }
    var report = NLBalance()
    let rows = [Float](repeating:0,count:25*12)
    let base = [UInt8](repeating:0,count:16384)
    var output = base
    for mask:UInt32 in [0,1,2,5,.max] {
        let status = nl_balance_grids_rgb(rows,25,4,2,mask,base,&output,&report,nil)
        #expect(status == 0 && output == base)
    }
    // Nothing can improve on an exact black solution. Ties retain pass zero.
    let status = nl_balance_grids_rgb(rows,25,4,2,3,base,&output,&report,nil)
    #expect(status == 1)
    #expect(report.individual.selected_pass == 0 && output == base)
    #expect(report.before_mix_mse == 0 && report.after_mix_mse == 0)
}

@Test func endpointBalanceUsesTrainingOnlyAndPreservesMaskDecoderAndInactiveNodes() throws {
    var project = try stateExample("Screen")
    var groups = try #require(project.stateGroups)
    // Keep all three moving nodes out of the stationary query set. Only
    // train the shutter to keep this test inexpensive.
    groups[0].variants = [LightVariant(name:"Idle")]
    groups[1].variants = [groups[1].variants[0]]
    groups[2].variants = [LightVariant(name:"Idle")]
    project.stateGroups = groups
    let earlier = try GeometryBake(project,refineEndpoints:true)
    let balanced = try GeometryBake(project,balanceEndpoints:true)
    project["warm"] = 2.25
    project["cool"] = 0.1
    let trainingOnly = try GeometryBake(project,study:false,balanceEndpoints:true)
    #expect(balanced.bytes == trainingOnly.bytes)
    #expect(balanced.bytes.count <= earlier.bytes.count && trainingOnly.endpointComparisons.isEmpty)
    #expect(balanced.patchSizes[0] == 0 && balanced.patchSizes[2] == 0)
    #expect(balanced.report.endpoints[0].balance == nil && balanced.report.endpoints[2].balance == nil)
    let original = earlier.report.endpoints[1], updated = balanced.report.endpoints[1]
    let stats = try #require(updated.balance)
    #expect(updated.boxBeforeBalance?.relativeMSE == original.boxFitted?.relativeMSE)
    #expect(updated.boxDedicated?.relativeMSE == original.boxDedicated?.relativeMSE)
    #expect(updated.changedCells == original.changedCells && updated.affectedLayers == original.affectedLayers)
    #expect(stats.beforeIndividualMSE == updated.refinement?.afterMSE)
    #expect(stats.afterIndividualMSE <= stats.beforeIndividualMSE && stats.afterMixMSE < stats.beforeMixMSE)
    #expect((1...stats.passes).contains(stats.selectedPass) && stats.passes <= 32)
    let field = balanced.field.prepared, previous = earlier.field.prepared, size = balanced.baseBytes
    let start = 2*size
    let gridEnd = 64+Int(field.withUnsafeBytes { $0.loadUnaligned(fromByteOffset:32,as:UInt32.self) })
    #expect(field.prefix(size) == previous.prefix(size))
    #expect(field[(start+gridEnd)..<(start+size)] == previous[(start+gridEnd)..<(start+size)])
    for index in stride(from:64,to:gridEnd,by:8) {
        let range = (start+index)..<(start+index+8)
        if previous[range] == previous[index..<(index+8)] { #expect(field[range] == previous[range]) }
    }
}

@Test func galleryProjectEmbedsThePublishedGeometryAndGroups() throws {
    let project = try stateExample("Gallery")
    let files = stateRoot.appendingPathComponent("Examples")
    let gltf = try Data(contentsOf:files.appendingPathComponent("Gallery.gltf"))
    let recipe = try Data(contentsOf:files.appendingPathComponent("Gallery.json"))
    #expect(project.input == gltf)
    #expect(try JSONDecoder().decode([LightStateGroup].self,from:recipe) == project.stateGroups)
    #expect(try project.meshNodes().map(\.name) == ["Gallery shell","Stone plinths","Display wing","Ceiling baffle"])
    let state = try StateGeometry(project)
    #expect(state.queries.count == 5880)
    #expect(throws:StudioError.self) { try state.scene([1,1,0]) }
    #expect(try state.scene([0,1,1]).surfaces.count == 34)
}

@Test func stateDirectoryIsAnOptionalRevisionThatPlainReadersReject() throws {
    var p = try stateExample()
    p["rays"] = 8
    p["epochs"] = 1
    p["level"] = 2
    let bake = try GeometryBake(p,study:false)
    var header = NLHeader()
    bake.bytes.withUnsafeBytes { source in withUnsafeMutableBytes(of:&header) { $0.copyMemory(from:UnsafeRawBufferPointer(rebasing:source[0..<64])) } }
    // The directory lives in NLGT 3. A reader that knows versions 1 and 2 refuses the file.
    #expect(header.version == 3 && nl_plain_header(header,bake.bytes.count) == 0)
    #expect(nl_validate(Array(bake.bytes),bake.bytes.count) == 1)
    // Inside it the plain field is unchanged: zeroing the six directory words gives a valid v1 header.
    let plain = nl_state_plain(header)
    #expect(plain.version == 1 && nl_plain_header(plain,bake.baseBytes) == 1)
    #expect(nl_plain_header(plain,bake.bytes.count) == 0)

    // Without groups the writer still produces version 1 or 2 with six zero words.
    var ungrouped = p
    ungrouped.stateGroups = nil
    #expect(ungrouped.version == 1)
    let scene = try BakeScene(ungrouped)
    for layers in [2,9] {
        let rows = try CPUReference.sample(scene,Array(scene.patches().prefix(120)),rays:8,layers:layers)
        let field = try Field(scene:scene,rows:rows,side:4,layers:layers,epochs:1)
        #expect(field.bytes[4] == (layers > 8 ? 2 : 1) && field.bytes[40..<64].allSatisfy { $0 == 0 })
        #expect(throws: StudioError.self) { try StateField(field.bytes) }
    }
}
