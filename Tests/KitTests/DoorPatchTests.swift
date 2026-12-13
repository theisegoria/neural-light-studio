import Foundation
import Metal
import Testing
import simd
@testable import StudioKit

@Test func doorPatchSizeQualityAndFrozenDecoder() throws {
    let bake = try DoorBake(Project())
    let report = bake.report
    #expect(report.heldOutCount == 280)
    #expect(report.heldOutActive > 0)
    #expect(report.activeCells > 0 && report.activeCells < 512)
    #expect(bake.patchBytes < bake.fieldBytes/2)
    #expect(report.poses.count == 5)
    #expect(report.poses.first?.outputBlend.relativeMSE == report.poses.first?.closedOnly.relativeMSE)
    #expect(report.poses.last?.outputBlend.relativeMSE == report.poses.last?.latentBlend.relativeMSE)
    #expect(report.poses[2].tracedBlend.peakRGBDistance > 0.01)
    let open = try #require(bake.openError), dedicated = try #require(bake.dedicatedError)
    print("Door sample · \(bake.patchBytes)/\(bake.fieldBytes) bytes · open relative MSE \(open) / dedicated \(dedicated)")
    #expect(open < (report.poses[4].closedOnly.relativeMSE ?? 0))
    #expect(open <= 1.1*dedicated)
    let patch = bake.patch, base = patch.base.bytes, prepared = patch.prepared.bytes
    let offset = 64+Int(base.withUnsafeBytes { $0.loadUnaligned(fromByteOffset:32,as:UInt32.self) })
    #expect(base.prefix(64) == prepared.prefix(64))
    #expect(base.suffix(from:offset) == prepared.suffix(from:offset))
    #expect(base != prepared)
    for point: V3 in [[1,1,1],[-0.01,0,0],[2.01,1,2]] {
        #expect(!patch.active(point))
        #expect(patch.decode(point,[0,1,0],[1,1],0.6) == patch.base.decode(point,[0,1,0],[1,1]))
    }
    for latent in [false,true] {
        let frame = try bake.preview(weight:0.45,latent:latent)
        #expect(frame.surfaces.count == 1 && frame.surfaces[0].vertices.count == (1960+8)*3)
    }
    #expect(throws:StudioError.self) { try bake.preview(weight:-1,latent:false) }
    var imported = Project()
    imported.input = Data()
    #expect(throws:StudioError.self) { try DoorBake(imported) }
}

@Test func doorPatchRejectsCorruptionAndHandlesNoChange() throws {
    var project = Project()
    project["rays"] = 8
    project["epochs"] = 1
    project["layers"] = 9
    let bake = try DoorBake(project)
    let patch = bake.patch
    for idx in [0,4,8,12,16,20,24,28,32,36,40,patch.bytes.count-1] {
        var mutated = patch.bytes
        mutated[idx] ^= 1
        #expect(throws:StudioError.self) { try DoorPatch(base:patch.base,bytes:mutated) }
    }
    for size in [0,39,40,patch.bytes.count-1] {
        #expect(throws:StudioError.self) { try DoorPatch(base:patch.base,bytes:patch.bytes.prefix(size)) }
    }
    #expect(throws:StudioError.self) { try DoorPatch(base:patch.prepared,bytes:patch.bytes) }
    #expect(throws:StudioError.self) { try DoorPatch(base:patch.base,bytes:patch.bytes,latentWeight:.nan) }
    let empty = try DoorPatch.fit(base:patch.base,cells:[],rows:[],epochs:1)
    #expect(empty.prepared.bytes == patch.base.bytes)
    #expect(!empty.active([0,0,0]))
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
    defer { try? FileManager.default.removeItem(at:folder) }
    try patch.base.bytes.write(to:folder.appendingPathComponent("Closed.nlight"))
    try patch.bytes.write(to:folder.appendingPathComponent("Open.nlightpatch"))
    try JSONEncoder().encode(bake.report).write(to:folder.appendingPathComponent("Door.json"))
    #expect(throws:StudioError.self) { try bake.export(to:folder) }
    let result = try Engine.run(["door-decode",folder.path,"0.5","0.4","0","0.5","0","1","0"])
    let direct = patch.decode([0.4,0,0.5],[0,1,0],bake.report.gains,0.5)
    #expect(result.split(separator:" ").compactMap { Float($0) } == [direct.x,direct.y,direct.z])
    #expect(throws:StudioError.self) { try Engine.run(["door-decode",folder.path,"2","0","0","0","1","0","0"]) }
}

@Test func doorPatchMetalParity() throws {
    var project = Project()
    project["epochs"] = 2
    project["rays"] = 8
    let bake = try DoorBake(project), patch = bake.patch
    let gpu = try #require(MTLCreateSystemDefaultDevice())
    let source = URL(fileURLWithPath:#filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Runtime/nlight_decode.metal")
    let library = try gpu.makeLibrary(source:String(contentsOf:source,encoding:.utf8),options:nil)
    let fn = try #require(library.makeFunction(name:"decodeDoorSamples"))
    let kernel = try gpu.makeComputePipelineState(function:fn)
    let queue = try #require(gpu.makeCommandQueue())
    var inputs = bake.queries.indices.filter { $0%7 == 3 }.flatMap { i in
        [bake.room.origin+bake.queries[i].center*bake.room.extent,bake.queries[i].normal]
    }
    inputs += [V3(1,1,1),V3(0,1,0),V3(2,0,2),V3(-1,0,0),V3(-0.001,0,0),V3(0,1,0)]
    let count = inputs.count/2, gains: [Float] = [0.7,1.3]
    func buffer(_ data: Data) throws -> MTLBuffer {
        try #require(data.withUnsafeBytes { gpu.makeBuffer(bytes:$0.baseAddress!,length:$0.count) })
    }
    let base = try buffer(patch.base.bytes), mask = try buffer(patch.bytes)
    let points = try buffer(inputs.withUnsafeBytes { Data($0) })
    let output = try #require(gpu.makeBuffer(length:count*MemoryLayout<V3>.stride,options:.storageModeShared))
    var peak: Float = 0
    for weight: Float in [0,0.5,1] {
        for latent in [false,true] {
            let state = try latent ? DoorPatch(base:patch.base,bytes:patch.bytes,latentWeight:weight) : patch
            let endpoint = try buffer(state.prepared.bytes)
            var w: Float = latent ? 1 : weight
            let command = try #require(queue.makeCommandBuffer())
            let enc = try #require(command.makeComputeCommandEncoder())
            enc.setComputePipelineState(kernel)
            enc.setBuffer(base,offset:0,index:0)
            enc.setBuffer(points,offset:0,index:1)
            gains.withUnsafeBytes { enc.setBytes($0.baseAddress!,length:$0.count,index:2) }
            enc.setBuffer(output,offset:0,index:3)
            enc.setBuffer(endpoint,offset:0,index:4)
            enc.setBuffer(mask,offset:0,index:5)
            enc.setBytes(&w,length:4,index:6)
            enc.dispatchThreads(MTLSize(width:count,height:1,depth:1),
                                threadsPerThreadgroup:MTLSize(width:kernel.threadExecutionWidth,height:1,depth:1))
            enc.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            try #require(command.status == .completed)
            let result = output.contents().assumingMemoryBound(to:V3.self)
            for i in 0..<count {
                let expected = state.decode(inputs[2*i],inputs[2*i+1],gains,w)
                let distance = simd_distance(expected,result[i])
                try #require(distance.isFinite)
                peak = max(peak,distance)
            }
        }
    }
    print("Door patch C99 / Metal · \(count*6) samples · peak RGB distance \(peak)")
    #expect(peak < 0.0001)
}

@Test func unchangedDoorSkipsPatchAndExplainsWhy() throws {
    var p = Project()
    p["epochs"] = 1
    p["rays"] = 8
    let bake = try DoorBake(p,openDegrees:0)
    #expect(bake.patchBytes == 0 && bake.report.preparedFieldBytes == 0)
    #expect(bake.report.noPatchReason != nil)
    #expect(bake.report.patchEpochs == 0 && bake.report.activeCells == 0)
    #expect(bake.report.poses.allSatisfy { $0.outputBlend.relativeMSE == $0.closedOnly.relativeMSE })
    #expect(throws:StudioError.self) { try DoorBake(p,openDegrees:91) }
}
