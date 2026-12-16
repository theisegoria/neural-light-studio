import Foundation
import Metal
import simd

/// Evaluate the same C99 queries with the portable state kernels. No sampling,
/// training or interpolation changes between the CPU and GPU comparisons.
extension PoseInspection {
    func metalComparison() throws -> Report {
        try Task.checkCancellation()
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw StudioError("A Metal device is required to check the pose decoders.")
        }
        let url = try Engine.decoderDirectory().appendingPathComponent("nlight_decode.metal")
        let library = try device.makeLibrary(source: String(contentsOf: url, encoding: .utf8), options: nil)
        func kernel(_ name: String) throws -> MTLComputePipelineState {
            guard let function = library.makeFunction(name: name) else { throw StudioError("Missing Metal state decoder.") }
            return try device.makeComputePipelineState(function: function)
        }
        let original = try kernel("decodeStateSamples")
        func buffer(_ data: Data) throws -> MTLBuffer {
            let storage = data.withUnsafeBytes { raw in
                raw.baseAddress.flatMap { device.makeBuffer(bytes: $0, length: raw.count, options: .storageModeShared) }
            }
            guard let storage else { throw StudioError("Could not allocate Metal state data.") }
            return storage
        }
        let count = report.receivers.count
        var points = [V3]()
        points.reserveCapacity(count * 2)
        for receiver in report.receivers { points.append(receiver.positionMeters); points.append(receiver.normal) }
        let queries = try buffer(points.withUnsafeBytes { Data($0) })
        let model = try buffer(field.file), endpoints = try buffer(field.prepared)
        guard let output = device.makeBuffer(length: count * MemoryLayout<V3>.stride, options: .storageModeShared) else {
            throw StudioError("Could not allocate the Metal pose output.")
        }
        var result = report
        for index in result.methods.indices {
            try Task.checkCancellation()
            let method = result.methods[index].method
            let pipeline = method == .corrected ? try kernel("decodeCorrectedStateSamples") : original
            let usesLatents = method == .latent
            let data = usesLatents ? try buffer(StateField(field.file, latent: report.weights).prepared) : endpoints
            let weights: [Float] = usesLatents ? report.weights.map { $0 > 0 ? 1 : 0 } : report.weights
            guard let command = queue.makeCommandBuffer(), let encoder = command.makeComputeCommandEncoder() else {
                throw StudioError("Could not start the Metal pose check.")
            }
            encoder.setComputePipelineState(pipeline)
            encoder.setBuffer(model, offset: 0, index: 0)
            encoder.setBuffer(queries, offset: 0, index: 1)
            report.gains.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 2) }
            encoder.setBuffer(output, offset: 0, index: 3)
            encoder.setBuffer(data, offset: 0, index: 4)
            weights.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 5) }
            if method == .corrected, let corrections {
                encoder.setBuffer(try buffer(corrections), offset: 0, index: 6)
            }
            encoder.dispatchThreads(MTLSize(width: count, height: 1, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: pipeline.threadExecutionWidth, height: 1, depth: 1))
            encoder.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            if let error = command.error { throw error }
            guard command.status == .completed else { throw StudioError("The Metal pose check did not complete.") }
            let rgb = output.contents().assumingMemoryBound(to: V3.self)
            var peak: Float = 0
            for (i, receiver) in report.receivers.enumerated() {
                guard let cpu = receiver.value(method) else { throw StudioError("Missing C99 pose result.") }
                let distance = simd_distance(cpu, rgb[i])
                guard distance.isFinite else { throw StudioError("Non-finite Metal pose result.") }
                peak = max(peak, distance)
            }
            result.methods[index].metalPeakRGB = peak
        }
        try Task.checkCancellation()
        result.metalDevice = device.name
        return result
    }
}
