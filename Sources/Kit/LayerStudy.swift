import Foundation
import simd

/// Fit the same lighting twice. Merging raw targets keeps all 32 physical lights in both experiments.
struct LayerStudy: Codable {
    struct Result: Codable {
        let layerCount: Int
        let fieldBytes: Int
        let relativeMSE: [Double?]
        let summedRelativeMSE: Double?
        let cpuSecondsPerMillion: Double
        let checksum: Float
        let gpu: DecodeProfile
    }
    let heldOutCount: Int
    let results: [Result]

    static func merge(_ rows: [Float], into count: Int) -> [Float] {
        precondition([8, 16, 32].contains(count) && rows.count.isMultiple(of: 102))
        if count == 32 { return rows }
        let width = 6 + count * 3
        var output = [Float](repeating: 0, count: rows.count / 102 * width)
        for row in 0..<(rows.count / 102) {
            let src = row * 102, dst = row * width
            for i in 0..<6 { output[dst+i] = rows[src+i] }
            for i in 0..<32 {
                let group = i / (32 / count)
                for c in 0..<3 { output[dst+6+group*3+c] += rows[src+6+i*3+c] }
            }
        }
        return output
    }

    static func run(_ project: Project) throws -> Self {
        guard project.lights == nil else {
            throw StudioError("The layer study merges the built-in ring of 32 lamps. Remove the explicit lights first.")
        }
        var study = project
        study["layers"] = 32
        let scene = try BakeScene(study)
        let patches = try scene.patches()
        let raw = try Sampler.run(scene, patches, rays: Int(study["rays"]), layers: 32)
        let held = patches.indices.filter { $0 % 7 == 3 }
        guard !held.isEmpty else { throw StudioError("No held-out samples in scene.") }
        let shader = try String(contentsOf: Engine.decoderDirectory().appendingPathComponent("nlight_decode.metal"), encoding: .utf8)
        var results: [Result] = []
        for count in [8, 16, 32] {
            try Task.checkCancellation()
            study["layers"] = Double(count)
            let rows = merge(raw, into: count)
            let bake = try Bake(study, fixedRows: rows)
            let gains = [Float](repeating: 1, count: count)
            let width = 6+3*count
            var errors = [Double](repeating: 0, count: count+1)
            var energy = errors
            let points = held.map { scene.origin + patches[$0].center * scene.extent }
            let normals = held.map { patches[$0].normal }
            for (i, row) in held.enumerated() {
                var total = V3.zero
                for layer in 0...count {
                    var weights = gains
                    let target: V3
                    if layer == count { target = total }
                    else {
                        let start = row * width + 6 + layer*3
                        target = V3(rows[start], rows[start+1], rows[start+2])
                        total += target
                        weights = [Float](repeating: 0, count: count)
                        weights[layer] = 1
                    }
                    let estimate = bake.field.decode(points[i], normals[i], weights)
                    errors[layer] += Double(simd_length_squared(estimate - target))
                    energy[layer] += Double(simd_length_squared(target))
                }
            }
            let loss = zip(errors, energy).map { error, power -> Double? in power > 1e-12 ? error / power : nil }
            let gpu = try DecodeProfile.measure(bake, gains: gains, shader: shader)
            var checksum: Float = 0
            let start = DispatchTime.now().uptimeNanoseconds
            for i in 0..<1_000_000 {
                if i.isMultiple(of: 4096) { try Task.checkCancellation() }
                let j = i % held.count
                checksum += bake.field.decode(points[j], normals[j], gains).x
            }
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
            results.append(Result(layerCount: count, fieldBytes: bake.field.bytes.count,
                relativeMSE: Array(loss.dropLast()), summedRelativeMSE: loss[count],
                cpuSecondsPerMillion: elapsed, checksum: checksum, gpu: gpu))
        }
        return Self(heldOutCount: held.count, results: results)
    }
}
