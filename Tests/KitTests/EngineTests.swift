import Foundation
import Testing
import simd
import Metal
@testable import StudioKit

@Test func sampleTilesKeepGlobalIndicesAndSeed() throws {
    let scene = try BakeScene(Project())
    let samples = try Array(scene.patches().prefix(251))
    let reference = try Sampler.run(scene, samples, rays: 8, layers: 8, batchLimit: 4096)
    let tiled = try Sampler.run(scene, samples, rays: 8, layers: 8, batchLimit: 37)
    #expect(tiled == reference)
    #expect(throws: StudioError.self) { try Sampler.run(scene, samples, rays: 8, layers: 33) }
}

@Test func invalidGeometry() {
    var p = Project()
    p.input = Data("{}".utf8)
    #expect(throws: (any Error).self) { try BakeScene(p) }
}

@Test func invalidHeader() {
    #expect(throws: StudioError.self) { try Field(Data(repeating:0,count:64)) }
}

@Test func parityAndBudget() throws {
    var p = Project()
    p["epochs"] = 2
    p["rays"] = 16
    let b = try Bake(p)
    #expect(b.validation.count == 840)
    #expect(b.probes.usedBytes+64 <= b.field.bytes.count)
    #expect(b.visible.usedBytes+64 <= b.field.bytes.count)
    let gains: [Float] = [0.6,1.1]
    let comparison = b.compare(gains)
    #expect(comparison[0][0] > 0.1)
    #expect(comparison[0].allSatisfy { $0.isFinite })
    var bad = b.field.bytes
    bad[12] = 9
    #expect(throws: StudioError.self) { try Field(bad) }
    #expect(throws: StudioError.self) { try Field(b.field.bytes.dropLast()) }
    let gpu = try #require(MTLCreateSystemDefaultDevice())
    let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Runtime/nlight_decode.metal")
    let library = try gpu.makeLibrary(source: String(contentsOf: source, encoding: .utf8), options: nil)
    let profile = try DecodeProfile.measure(b, gains: gains, shader: String(contentsOf: source, encoding: .utf8),
                                            width: 97, height: 55, repetitions: 2)
    #expect(profile.uniqueSamples == b.validation.count)
    #expect(profile.gpuMilliseconds.count == 2)
    #expect(profile.nanosecondsPerPoint > 0)
    #expect(profile.maxReferenceDistance < 0.0001)
    let fn = try #require(library.makeFunction(name:"decodeSamples"))
    let kernel = try gpu.makeComputePipelineState(function:fn)
    let queue = try #require(gpu.makeCommandQueue())
    let command = try #require(queue.makeCommandBuffer())
    let enc = try #require(command.makeComputeCommandEncoder())
    let inputs = b.validation.sorted().flatMap { i in
        [b.scene.origin + b.patches[i].center*b.scene.extent, b.patches[i].normal]
    }
    let count = inputs.count / 2
    let body = try #require(b.field.bytes.withUnsafeBytes { gpu.makeBuffer(bytes: $0.baseAddress!, length: $0.count) })
    let points = try #require(inputs.withUnsafeBytes { gpu.makeBuffer(bytes: $0.baseAddress!, length: $0.count) })
    let output = try #require(gpu.makeBuffer(length: count*MemoryLayout<V3>.stride,options: .storageModeShared))
    enc.setComputePipelineState(kernel)
    enc.setBuffer(body,offset:0,index:0)
    enc.setBuffer(points,offset:0,index:1)
    gains.withUnsafeBytes { enc.setBytes($0.baseAddress!,length:$0.count,index:2) }
    enc.setBuffer(output,offset:0,index:3)
    enc.dispatchThreads(MTLSize(width: count,height:1,depth:1),threadsPerThreadgroup: MTLSize(width:kernel.threadExecutionWidth,height:1,depth:1))
    enc.endEncoding()
    command.commit()
    command.waitUntilCompleted()
    try #require(command.status == .completed)
    let result = output.contents().assumingMemoryBound(to:V3.self)
    var peak: Float = 0
    for i in 0..<count {
        let cpu = b.field.decode(inputs[2*i], inputs[2*i+1], gains)
        let delta = simd_distance(cpu,result[i])
        try #require(delta.isFinite)
        peak = max(peak, delta)
    }
    print("NLight C99 / Metal · \(count) positions · peak RGB distance \(peak)")
    #expect(peak < 0.0001)
}

@Test func layerMixAndComparisonMetrics() throws {
    var p = Project()
    p["epochs"] = 1
    p["rays"] = 8
    let report = try Engine.comparison(p,retrain:true,mark:true) { epoch, loss in
        #expect(epoch == 1)
        #expect(loss.isFinite)
    }
    #expect(report.results.count == 4)
    #expect(report.boundaryCount > 0)
    #expect(report.results.allSatisfy { $0.bytes <= Engine.byteCount(p) })
    #expect(report.surfaces.allSatisfy { !$0.vertices.isEmpty })
    let model = try Engine.bake(p,retrain:false) { _,_ in Issue.record("Cached field was retrained.") }
    p["lamp0"] = 0.0
    p["lamp1"] = 0.0
    let mixed = try Engine.bake(p,retrain:false) { _,_ in Issue.record("Mixing must not retrain the field.") }
    #expect(model.field.bytes == mixed.field.bytes)
    #expect(mixed.field.decode(V3(0.4,0,0.2),V3(0,1,0),Engine.gains(p)) == V3.zero)
    #expect(model.field.bytes.count == Engine.byteCount(p))
}

@Test func cancelledTrainingDoesNotReplaceField() async {
    let task = Task.detached {
        var p = Project()
        p["epochs"] = 50
        return try Engine.comparison(p,retrain:true,mark:false) { _,_ in }
    }
    task.cancel()
    do {
        _ = try await task.value
        Issue.record("Cancelled job completed.")
    } catch is CancellationError {
    } catch {
        Issue.record("Unexpected cancellation error: \(error)")
    }
}
