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
    try #require(report.surfaces.count == 6)
    let preview = try Engine.preview(p, mode: 4, time: 0)
    // Optional leak markers follow the patch triangles in the comparison.
    let matchingError = report.surfaces[5].vertices.prefix(preview.mesh.vertices.count)
        .elementsEqual(preview.mesh.vertices) { $0.position == $1.position && $0.color == $1.color }
    #expect(matchingError)
    let model = try Engine.bake(p,retrain:false) { _,_ in Issue.record("Cached field was retrained.") }
    p["lamp0"] = 0.0
    p["lamp1"] = 0.0
    let mixed = try Engine.bake(p,retrain:false) { _,_ in Issue.record("Mixing must not retrain the field.") }
    #expect(model.field.bytes == mixed.field.bytes)
    #expect(mixed.field.decode(V3(0.4,0,0.2),V3(0,1,0),Engine.gains(p)) == V3.zero)
    #expect(model.field.bytes.count == Engine.byteCount(p))
}

@Test func comparisonWipePreservesMeasuredColorsAcrossCameraAngles() throws {
    let gpu = try #require(MTLCreateSystemDefaultDevice())
    let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("App/Scene.metal")
    let library = try gpu.makeLibrary(source: String(contentsOf: source, encoding: .utf8), options: nil)
    let descriptor = MTLRenderPipelineDescriptor()
    let vertex = try #require(library.makeFunction(name: "comparisonVertex"))
    let fragment = try #require(library.makeFunction(name: "comparisonFragment"))
    descriptor.vertexFunction = vertex
    descriptor.fragmentFunction = fragment
    descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm_srgb
    let pipeline = try gpu.makeRenderPipelineState(descriptor: descriptor)
    let queue = try #require(gpu.makeCommandQueue())
    let width = 63, height = 41
    let spec = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
                                                       width: width, height: height, mipmapped: false)
    spec.storageMode = .shared
    spec.usage = .renderTarget
    let target = try #require(gpu.makeTexture(descriptor: spec))
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = target
    pass.colorAttachments[0].loadAction = .clear
    pass.colorAttachments[0].storeAction = .store

    func quad(_ distance: Float) throws -> MTLBuffer {
        let a = V3(-1,-1,0), b = V3(1,-1,0), c = V3(1,1,0), d = V3(-1,1,0)
        var mesh = Mesh()
        // Opposite winding on purpose. Neither normal should change the measured colour.
        mesh.triangle(a,b,c,Engine.errorColor(distance))
        mesh.triangle(a,d,c,Engine.errorColor(distance))
        return try #require(mesh.vertices.withUnsafeBytes {
            gpu.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
        })
    }
    let left = try quad(0), right = try quad(0.25)
    let aspect = Float(width) / Float(height)
    for pose in [SIMD4<Float>(0,0,3,aspect), SIMD4<Float>(0.4,0.2,3,aspect)] {
        var camera = pose
        for column in [0, 1, 32, width - 1, width] {
            var divider = Float(column)
            let command = try #require(queue.makeCommandBuffer())
            let encoder = try #require(command.makeRenderCommandEncoder(descriptor: pass))
            encoder.setRenderPipelineState(pipeline)
            encoder.setVertexBuffer(left, offset: 0, index: 0)
            encoder.setVertexBytes(&camera, length: MemoryLayout<SIMD4<Float>>.stride, index: 1)
            encoder.setVertexBuffer(right, offset: 0, index: 2)
            encoder.setFragmentBytes(&divider, length: MemoryLayout<Float>.stride, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            encoder.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            try #require(command.status == .completed)
            var pixels = [SIMD4<UInt8>](repeating: .zero, count: width * height)
            pixels.withUnsafeMutableBytes {
                target.getBytes($0.baseAddress!, bytesPerRow: width * 4,
                                from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            }
            // Linear 0.25 encodes to sRGB byte 137. Allow one quantisation step.
            let mismatches = pixels.indices.filter { i in
                let pixel = pixels[i]
                let expected = i % width < column ? SIMD4<Int>(137,0,0,255) : SIMD4<Int>(0,137,255,255)
                return (0..<4).contains { abs(Int(pixel[$0]) - expected[$0]) > 1 }
            }.count
            #expect(mismatches == 0, "Divider column \(column), camera \(pose)")
        }
    }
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
