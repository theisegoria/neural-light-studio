import Foundation
import Metal
import simd

/// A compute-only measurement of the portable decoder. Does not include rasterisation.
struct DecodeProfile: Codable {
    let device: String
    let width: Int
    let height: Int
    let uniqueSamples: Int
    let layers: Int
    let gpuMilliseconds: [Double]
    let medianGPUTimeMS: Double
    let nanosecondsPerPoint: Double
    let maxReferenceDistance: Float

    static func measure(_ bake: Bake, gains: [Float], shader: String,
                        width: Int = 2560, height: Int = 1440, repetitions: Int = 7) throws -> Self {
        let held = bake.validation.sorted()
        guard (1...4096).contains(width), (1...2160).contains(height), (1...31).contains(repetitions),
              !held.isEmpty, gains.count == bake.field.layers, gains.allSatisfy(\.isFinite) else {
            throw StudioError("Invalid decode benchmark settings.")
        }
        try Task.checkCancellation()
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw StudioError("A Metal device is required for the decode benchmark.")
        }
        let library = try device.makeLibrary(source: shader, options: nil)
        guard let kernel = library.makeFunction(name: "decodeSamples") else {
            throw StudioError("The runtime shader is missing decodeSamples.")
        }
        let pipeline = try device.makeComputePipelineState(function: kernel)
        let count = width * height
        let size = count * MemoryLayout<V3>.stride
        let model = bake.field.bytes.withUnsafeBytes { storage in
            storage.baseAddress.flatMap { device.makeBuffer(bytes: $0, length: storage.count, options: .storageModeShared) }
        }
        guard let model, let input = device.makeBuffer(length: size * 2, options: .storageModeShared),
              let output = device.makeBuffer(length: size, options: .storageModeShared) else {
            throw StudioError("Insufficient shared memory for the decode benchmark.")
        }
        let points = input.contents().bindMemory(to: V3.self, capacity: 2 * count)
        let uniqueSamples = min(count, held.count)
        for i in 0..<uniqueSamples {
            let face = bake.patches[held[i]]
            points[2*i] = bake.scene.origin + face.center * bake.scene.extent
            points[2*i+1] = face.normal
        }
        // Repeat the same surface queries. The workload size matches the requested raster size.
        var filled = uniqueSamples
        while filled < count {
            let next = min(filled, count - filled)
            input.contents().advanced(by: filled * 2 * MemoryLayout<V3>.stride)
                .copyMemory(from: input.contents(), byteCount: next * 2 * MemoryLayout<V3>.stride)
            filled += next
        }
        var times = [Double]()
        for iteration in 0...repetitions {
            try Task.checkCancellation()
            guard let command = queue.makeCommandBuffer(), let encoder = command.makeComputeCommandEncoder() else {
                throw StudioError("Could not start the decode benchmark.")
            }
            encoder.setComputePipelineState(pipeline)
            encoder.setBuffer(model, offset: 0, index: 0)
            encoder.setBuffer(input, offset: 0, index: 1)
            gains.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 2) }
            encoder.setBuffer(output, offset: 0, index: 3)
            encoder.dispatchThreads(MTLSize(width: count, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: pipeline.threadExecutionWidth, height: 1, depth: 1))
            encoder.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            if let error = command.error { throw error }
            let interval = (command.gpuEndTime - command.gpuStartTime) * 1000
            guard command.status == .completed, interval > 0, interval.isFinite else {
                throw StudioError("The GPU did not provide a valid timing interval.")
            }
            if iteration > 0 { times.append(interval) }
        }
        let decoded = output.contents().assumingMemoryBound(to: V3.self)
        var maxDistance: Float = 0
        for i in 0..<uniqueSamples {
            let rgb = bake.field.decode(points[2*i], points[2*i+1], gains)
            let distance = simd_distance(rgb, decoded[i])
            guard distance.isFinite else { throw StudioError("Nonfinite decoder result.") }
            maxDistance = max(maxDistance, distance)
        }
        let sorted = times.sorted()
        let median = (sorted[(repetitions - 1)/2] + sorted[repetitions/2]) / 2
        return Self(device: device.name, width: width, height: height, uniqueSamples: uniqueSamples,
                    layers: gains.count, gpuMilliseconds: times, medianGPUTimeMS: median,
                    nanosecondsPerPoint: median * 1_000_000 / Double(count), maxReferenceDistance: maxDistance)
    }
}
