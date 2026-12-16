import Foundation
import simd

extension PoseInspection {
    public enum Display: String, Sendable {
        case error, reference, decoded
    }

    public struct Frame: Sendable {
        public let mesh: Mesh
        public let ranked: [Receiver]
    }

    public func viewPosition(_ receiver: Receiver) -> SIMD3<Float> {
        ((receiver.positionMeters - scene.origin) / scene.extent - 0.5) * 1.86
    }

    /// Draw the evaluated receiver patches in their real locations. Keep
    /// unmeasured surfaces neutral, including the moving occluders.
    public func frame(method: Method, scope: Scope, display: Display) throws -> Frame {
        guard report.methods.contains(where: { $0.method == method }) else {
            throw StudioError("This bake has no correction field.")
        }
        try Task.checkCancellation()
        let selected = report.receivers.filter { $0.matches(scope, method: method) }
        var colors = [Int: V3]()
        for sample in selected {
            guard let value = sample.value(method) else { throw StudioError("Missing pose measurement.") }
            if display == .error {
                let delta = value - sample.reference
                let amount = sqrt(min(1, simd_length(delta) / report.errorScaleRGB))
                let hue = simd_dot(delta, V3(0.2126, 0.7152, 0.0722)) >= 0 ? V3(1,0.225,0.015) : V3(0.02,0.49,1)
                colors[sample.id] = V3(repeating: 0.055) * (1 - amount) + hue * amount
            } else {
                let light = simd_max(.zero, (display == .decoded ? value : sample.reference) * exposure)
                colors[sample.id] = light / (1 + light)
            }
        }
        var mesh = Mesh()
        func add(_ f: Triangle, _ color: V3) {
            mesh.triangle((f.a-0.5)*1.86, (f.b-0.5)*1.86, (f.c-0.5)*1.86, color)
        }
        for (i, f) in geometry.queries.enumerated() {
            if i.isMultiple(of: 1024) { try Task.checkCancellation() }
            let gray = 0.018 + 0.055 * abs(simd_dot(f.normal, V3(0.3,0.8,0.5)))
            add(f, colors[i] ?? V3(repeating: gray))
        }
        for f in scene.surfaces where geometry.groupByNode[f.node] != nil { add(f, V3(repeating: 0.145)) }
        let ranked = selected.sorted {
            let a = $0.error(method) ?? 0, b = $1.error(method) ?? 0
            return a == b ? $0.id < $1.id : a > b
        }
        return Frame(mesh: mesh, ranked: ranked)
    }
}
