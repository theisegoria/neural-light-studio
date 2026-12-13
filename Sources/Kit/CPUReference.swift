import Baker
import Foundation
import simd

extension Engine {
    /// Trace the project's static geometry without training or accessing Metal.
    /// Rows are XYZ, normal XYZ, then linear RGB per lamp, before preview gains.
    public static func cpuSamples(_ project: Project, heldOutOnly: Bool = false) throws -> [Float] {
        guard let rays = Int(exactly: project["rays"]), let layers = Int(exactly: project["layers"]),
              (1...256).contains(rays), (1...32).contains(layers) else {
            throw StudioError("Use an integer ray budget and 1–32 light layers.")
        }
        let scene = try BakeScene(project)
        let queries = try scene.patches()
        let selection = heldOutOnly ? queries.indices.filter { $0 % 7 == 3 } : nil
        return try CPUReference.sample(scene,queries,rays:rays,layers:layers,indices:selection)
    }
}

/// The native reference only shares input geometry and the ray sequence with Metal.
enum CPUReference {
    static func sample(_ scene: BakeScene, _ queries: [Triangle], rays: Int, layers: Int,
                       indices: [Int]? = nil) throws -> [Float] {
        let order = indices ?? Array(queries.indices)
        guard !scene.surfaces.isEmpty, !order.isEmpty, order.allSatisfy(queries.indices.contains),
              (1...256).contains(rays), (1...32).contains(layers),
              let faceCount = Int32(exactly: scene.surfaces.count), let rowCount = Int32(exactly: order.count),
              queries.count <= Int(UInt32.max) else {
            throw StudioError("Invalid CPU reference geometry, sample order, ray budget or layer count.")
        }
        try Task.checkCancellation()
        var geometry = [Float]()
        geometry.reserveCapacity(12 * scene.surfaces.count)
        for (i, face) in scene.surfaces.enumerated() {
            if i.isMultiple(of: 1024) { try Task.checkCancellation() }
            for p in [face.a,face.b,face.c,face.color] {
                geometry.append(p.x); geometry.append(p.y); geometry.append(p.z)
            }
        }
        var input = [Float]()
        input.reserveCapacity(6 * order.count)
        for id in order {
            let p = queries[id].center, n = queries[id].normal
            input.append(contentsOf: [p.x,p.y,p.z,n.x,n.y,n.z])
        }
        let ids = order.map(UInt32.init)
        var rows = [Float](repeating: 0, count: order.count * (6+3*layers))
        let rig = try scene.lights.map { try RigLight.packed($0,layers:layers) }
        let status = nl_trace_reference_rig(geometry,faceCount,input,ids,rowCount,Int32(rays),Int32(layers),
                                            rig,Int32((rig?.count ?? 0)/RigLight.packedStride),&rows) {
            Task.isCancelled ? 1 : 0
        }
        try Task.checkCancellation()
        guard status == 1, rows.allSatisfy(\.isFinite) else {
            throw StudioError("CPU reference tracing failed. Check scene coordinates and normals.")
        }
        return rows
    }

    static func layer(_ rows: [Float], row: Int, count: Int, light: Int) -> V3 {
        let offset = row*(6+3*count)+6+light*3
        return V3(rows[offset],rows[offset+1],rows[offset+2])
    }

    static func mixed(_ rows: [Float], row: Int, gains: [Float]) -> V3 {
        var rgb = V3.zero
        for k in gains.indices {
            rgb += layer(rows,row:row,count:gains.count,light:k)*gains[k]
        }
        return rgb
    }
}

struct ReferenceError: Codable, Sendable {
    let relativeMSE: Double?
    let peakRGBDistance: Double
    let rmsRGBDistance: Double

    init(_ predicted: [V3], reference: [V3]) {
        precondition(predicted.count == reference.count && !predicted.isEmpty)
        var error = 0.0, energy = 0.0, peak = 0.0
        for i in reference.indices {
            let e = Double(simd_length_squared(predicted[i]-reference[i]))
            error += e
            energy += Double(simd_length_squared(reference[i]))
            peak = max(peak,e)
        }
        relativeMSE = energy > 1e-12 ? error/energy : nil
        peakRGBDistance = sqrt(peak)
        rmsRGBDistance = sqrt(error/Double(reference.count))
    }
}

struct CPUReport: Codable {
    struct Comparison: Codable {
        let metal: ReferenceError
        let neural: ReferenceError
        let perLayerMetal: [ReferenceError]
        let neuralAgainstMetal: ReferenceError
    }
    let heldOutCount, totalCount, rays, layers, litCount: Int
    let meanRGB: [Double]
    let cpuMilliseconds: Double
    let comparison: Comparison?

    static func run(_ project: Project, compareMetal: Bool) throws -> Self {
        let scene = try BakeScene(project), patches = try scene.patches()
        let held = patches.indices.filter { $0 % 7 == 3 }
        guard !held.isEmpty else { throw StudioError("No held-out surfaces to trace.") }
        let gains = Engine.gains(project)
        let layers = gains.count, rays = Int(project["rays"])
        let start = DispatchTime.now().uptimeNanoseconds
        let cpu = try CPUReference.sample(scene,patches,rays:rays,layers:layers,indices:held)
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds-start)/1e6
        let expected = held.indices.map { CPUReference.mixed(cpu,row:$0,gains:gains) }
        let lit = expected.filter { simd_length_squared($0) > 1e-12 }.count
        let average = expected.reduce(V3.zero,+)/Float(held.count)
        var comparisons: Comparison?
        if compareMetal {
            let result = try Engine.bake(project,retrain:false) { _,_ in }
            let gpu = held.map { CPUReference.mixed(result.rows,row:$0,gains:gains) }
            let field = held.map { index in
                let p = patches[index]
                return result.field.decode(scene.origin+p.center*scene.extent,p.normal,gains)
            }
            let errors = gains.indices.map { layer in
                let prediction = held.map { CPUReference.layer(result.rows,row:$0,count:layers,light:layer) }
                let target = held.indices.map { CPUReference.layer(cpu,row:$0,count:layers,light:layer) }
                return ReferenceError(prediction, reference: target)
            }
            comparisons = Comparison(metal:ReferenceError(gpu,reference:expected),
                neural:ReferenceError(field,reference:expected),perLayerMetal:errors,
                neuralAgainstMetal:ReferenceError(field,reference:gpu))
        }
        return CPUReport(heldOutCount:held.count,totalCount:patches.count,rays:rays,layers:layers,
                         litCount:lit,meanRGB:[Double(average.x),Double(average.y),Double(average.z)],
                         cpuMilliseconds:elapsed,comparison:comparisons)
    }
}
