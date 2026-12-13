import Foundation
import Metal
import simd
import Testing
@testable import StudioKit
import LightRuntime

private let stateRoot = URL(fileURLWithPath:#filePath).deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()

private func stateExample() throws -> Project {
    try Project.read(Data(contentsOf:stateRoot.appendingPathComponent("Examples/Shutters.nlightproject")))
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

@Test func stateFileRoundTripAndIntegrity() throws {
    let p = try stateExample(), bake = try GeometryBake(p), report = bake.report
    let field = bake.field, bytes = bake.bytes
    #expect(report.endpoints.count == 4 && report.poses.count == 15)
    #expect(report.endpoints.prefix(3).allSatisfy { $0.meetsProposedLimit == true && $0.patchBytes < report.baseBytes })
    #expect(report.endpoints[1].heldOutInBox > report.endpoints[1].heldOutActive)
    #expect(report.endpoints[1].heldOutInBox == report.heldOut)
    #expect(report.endpoints[1].boxFitted != nil && report.endpoints[1].boxDedicated != nil)
    #expect(report.endpoints[3].skipped != nil && report.endpoints[3].patchBytes == 0)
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
    let p = try stateExample(), bake = try GeometryBake(p,study:false,corrections:true)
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
    let selections: [[Float]] = [[0,0,0,0],[1,0,0,0],[0,0.35,0,0],[0,0,0,1],[1,0,1,0],[0.21,0,0.68,0]]
    for selection in selections + [[0,1,1,0],[0,0.5,0.5,0],[0.5,0,0,0]] {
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
    print("Scene state C99 / Metal · \(count*(selections.count+3)*3) samples · peak RGB distance \(peak)")
    #expect(peak < 0.0001)
}

@Test func calibratedStateFieldIsOptionalBoundedAndModelSpecific() throws {
    let project = try stateExample()
    let bake = try GeometryBake(project,corrections:true)
    let extra = try #require(bake.correctionBytes)
    let study = try #require(bake.report.corrections)
    let state = bake.field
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
