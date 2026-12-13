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
    let p = try stateExample(), bake = try GeometryBake(p,study:false)
    let gpu = try #require(MTLCreateSystemDefaultDevice())
    let source = stateRoot.appendingPathComponent("Runtime/nlight_decode.metal")
    let library = try gpu.makeLibrary(source:String(contentsOf:source,encoding:.utf8),options:nil)
    let fn = try #require(library.makeFunction(name:"decodeStateSamples"))
    let kernel = try gpu.makeComputePipelineState(function:fn)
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
    let file = try buffer(bake.bytes), points = try buffer(inputs.withUnsafeBytes { Data($0) })
    let output = try #require(gpu.makeBuffer(length:count*MemoryLayout<V3>.stride,options:.storageModeShared))
    var peak: Float = 0
    let selections: [[Float]] = [[0,0,0,0],[1,0,0,0],[0,0.35,0,0],[0,0,0,1],[1,0,1,0],[0.21,0,0.68,0]]
    for selection in selections {
        for latent in [false,true] {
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
            enc.dispatchThreads(MTLSize(width:count,height:1,depth:1),
                                threadsPerThreadgroup:MTLSize(width:kernel.threadExecutionWidth,height:1,depth:1))
            enc.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            try #require(command.status == .completed)
            let result = output.contents().assumingMemoryBound(to:V3.self)
            for i in 0..<count {
                let expected = state.decode(inputs[2*i],inputs[2*i+1],gains,weights)
                let d = simd_distance(expected,result[i])
                try #require(d.isFinite)
                peak = max(peak,d)
            }
        }
    }
    print("Scene state C99 / Metal · \(count*selections.count*2) samples · peak RGB distance \(peak)")
    #expect(peak < 0.0001)
}
