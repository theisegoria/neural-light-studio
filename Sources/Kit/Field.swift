import Foundation
import simd
import Baker
import LightRuntime

final class EpochSink: Sendable {
    let send: @Sendable (Int, Float) -> Void
    init(_ send: @escaping @Sendable (Int,Float) -> Void) { self.send = send }
}

struct Field: Sendable {
    let bytes: Data
    let layers: Int

    init(_ data: Data) throws {
        guard data.withUnsafeBytes({ nl_validate($0.baseAddress, $0.count) != 0 }) else {
            throw StudioError("Invalid or unsupported NLGT data.")
        }
        layers = Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 12, as: UInt32.self) })
        bytes = data
    }

    init(scene: BakeScene, rows: [Float], side: Int, layers: Int, epochs: Int, condition: [Float]? = nil,
         progress: @escaping @Sendable (Int,Float) -> Void = { _,_ in }) throws {
        let width = 6+3*layers
        let samples = rows.count / width
        guard samples > 0, rows.count == samples*width else { throw StudioError("No samples for training.") }
        var header = NLHeader()
        header.magic = 0x54474c4e
        header.version = layers > 8 ? 2 : 1
        header.side = UInt32(side)
        header.layers = UInt32(layers)
        header.origin = (scene.origin.x, scene.origin.y, scene.origin.z)
        header.extent = scene.extent
        header.grid_bytes = UInt32(nl_grid_bytes(header.side))
        header.weight_count = nl_weights(header.layers)
        var data = withUnsafeBytes(of: header) { Data($0) }
        data.append(Data(count: Int(header.grid_bytes + 4*header.weight_count)))
        if let condition {
            guard condition.count == rows.count else { throw StudioError("Mismatched decoder training rows.") }
            let complete = data.withUnsafeMutableBytes { buffer in
                nl_train_conditioned(rows,condition,Int32(samples),Int32(side),Int32(layers),Int32(epochs),
                    buffer.baseAddress!.advanced(by:64).assumingMemoryBound(to:UInt8.self)) { _,_,_ in
                        Task.isCancelled ? 0 : 1
                    }
            }
            try Task.checkCancellation()
            guard complete != 0 else { throw StudioError("Could not train the shared decoder.") }
            try self.init(data)
            return
        }
        let sink = EpochSink(progress)
        let complete = withExtendedLifetime(sink) {
            data.withUnsafeMutableBytes { buffer in
            nl_train(rows, Int32(samples), Int32(side), Int32(layers), Int32(epochs), 1729,
                     buffer.baseAddress!.advanced(by: 64).assumingMemoryBound(to: UInt8.self), { context, i, value in
                if Task.isCancelled { return 0 }
                Unmanaged<EpochSink>.fromOpaque(context!).takeUnretainedValue().send(Int(i),value)
                return 1
            }, Unmanaged.passUnretained(sink).toOpaque())
            }
        }
        guard complete != 0 else { throw CancellationError() }
        try self.init(data)
    }

    func decode(_ point: V3, _ normal: V3, _ gains: [Float]) -> V3 {
        var p = point, n = normal, rgb = V3.zero
        precondition(gains.count == layers)
        bytes.withUnsafeBytes { buffer in
            withUnsafeBytes(of: &p) { pos in
                withUnsafeBytes(of: &n) { axis in
                    withUnsafeMutableBytes(of: &rgb) { result in
                        nl_decode(buffer.baseAddress, pos.bindMemory(to: Float.self).baseAddress,
                                  axis.bindMemory(to: Float.self).baseAddress, gains, result.bindMemory(to: Float.self).baseAddress)
                    }
                }
            }
        }
        return rgb
    }

    /// One packed RGB triple per lamp, before any gains. Like nl_decode, this
    /// reads the base field even when the file has a geometry-state directory.
    func decodeLayers(_ point: V3, _ normal: V3, into values: inout [Float]) {
        precondition(values.count == 3 * layers)
        var p = point, n = normal
        bytes.withUnsafeBytes { buffer in
            withUnsafeBytes(of: &p) { pos in
                withUnsafeBytes(of: &n) { axis in
                    nl_logits(buffer.baseAddress, pos.bindMemory(to: Float.self).baseAddress,
                              axis.bindMemory(to: Float.self).baseAddress, &values)
                }
            }
        }
        for i in values.indices {
            let light = expm1f(values[i])
            if light == .infinity {
                // A malformed field can overflow. Preserve the reference decoder's
                // IEEE behaviour for zero gains multiplied by an infinite channel.
                var gains = [Float](repeating: 0, count: layers)
                for k in gains.indices {
                    gains[k] = 1
                    let rgb = decode(point, normal, gains)
                    gains[k] = 0
                    for c in 0..<3 { values[3*k+c] = rgb[c] }
                }
                return
            }
            values[i] = light > 0 ? light : 0
        }
    }
}

/// An order-two directional fit on a uniform probe grid. Each cell stores
/// 9 RGB coefficients per light, plus the optional mean surface position.
struct ProbeGrid {
    let side: Int
    let shape: SIMD3<Int>
    let width: Int
    let bands: Int
    let visibility: Bool
    var table: [Float]
    let budget: Int
    var usedBytes: Int { table.count * 4 }
    init(samples: [Float], layers: Int, budget: Int, visibility: Bool, order: Int = 2, dimensions: SIMD3<Int>? = nil) {
        self.budget = budget
        self.visibility = visibility
        bands = order == 1 ? 4:9
        width = layers * 3 * bands + (visibility ? 3:0)
        side = max(1,Int(pow(Double(budget - 64) / Double(width * 4),1.0/3.0)))
        shape = dimensions ?? SIMD3<Int>(repeating:side)
        let count = shape.x*shape.y*shape.z
        table = [Float](repeating: 0, count: count*width)
        var positions = [V3](repeating: .zero,count: count)
        var weights = [Float](repeating: 0,count: count)
        let step = 6+3*layers
        for offset in stride(from: 0, to: samples.count, by: step) {
            let p = V3(samples[offset],samples[offset+1],samples[offset+2])
            for (cell,w) in neighbours(p) {
                weights[cell] += w
                positions[cell] += p*w
            }
        }
        if visibility {
            for cell in 0..<count where weights[cell] > 0 {
                for i in 0..<3 { table[(cell+1)*width-3+i] = positions[cell][i]/weights[cell] }
            }
        }
        // Normalized LMS fits all coefficients to the same training samples as the field.
        for _ in 0..<4 {
            for offset in stride(from: 0, to: samples.count, by: step) {
                let p = V3(samples[offset],samples[offset+1],samples[offset+2])
                let n = V3(samples[offset+3],samples[offset+4],samples[offset+5])
                let basis = sh(n)
                let norm = basis.reduce(Float.zero) { $0+$1*$1 }
                for (cell,w) in neighbours(p) where w > 0.001 {
                    for c in 0..<(3*layers) {
                        let index = cell*width + c*bands
                        var estimate: Float = 0
                        for j in 0..<bands { estimate += table[index+j]*basis[j] }
                        let residual = (samples[offset+6+c]-estimate)*min(0.42,2*w)/norm
                        for j in 0..<bands { table[index+j] += residual*basis[j] }
                    }
                }
            }
        }
    }
    func sh(_ n: V3) -> [Float] {
        if bands == 4 { return [1,n.x,n.y,n.z] }
        return [1,n.x,n.y,n.z,n.x*n.y,n.y*n.z,3*n.z*n.z-1,n.x*n.z,n.x*n.x-n.y*n.y]
    }
    func neighbours(_ p: V3) -> [(Int,Float)] {
        let q = simd_clamp(p*V3(shape)-0.5,.zero,V3(shape)-1)
        let base = SIMD3<Int>(q)
        let f = q-V3(base)
        var result: [(Int,Float)] = []
        for i in 0..<8 {
            let dx = i&1, dy = (i>>1)&1, dz = i>>2
            let w = (dx == 1 ? f.x:1-f.x)*(dy == 1 ? f.y:1-f.y)*(dz == 1 ? f.z:1-f.z)
            if w>0 { result.append((base.x+dx+shape.x*((base.y+dy)+shape.y*(base.z+dz)),w)) }
        }
        return result
    }
    func decode(_ p: V3, _ normal: V3, _ gains: [Float]) -> V3 {
        let basis = sh(normal)
        var result = V3.zero, total: Float = 0
        for (cell,w) in neighbours(p) {
            var weight = w
            if visibility {
                let k = (cell+1)*width-3
                let mean = V3(table[k],table[k+1],table[k+2])
                weight *= exp(-8 * Float(shape.y) * abs(simd_dot(p-mean,normal)))
            }
            for layer in gains.indices {
                for c in 0..<3 {
                    let index = cell*width + (layer*3+c)*bands
                    var v: Float = 0
                    for j in 0..<bands { v += table[index+j]*basis[j] }
                    result[c] += max(0,v)*weight*gains[layer]
                }
            }
            total += weight
        }
        return result/max(1e-8,total)
    }
}
