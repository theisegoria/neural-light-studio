import CompanionFormat
import SwiftUI

/// A plan of the room from above (X to the right, Z downward) with the lamps and
/// the camera of each shot. A tap reports the world X and Z under the finger.
struct PlanView: View {
    var surfaces: [RoomSurface]
    var lamps: [Lamp]
    var cameras: [ShotCamera]
    var onTap: ((Float, Float) -> Void)?

    private var bounds: (lo: SIMD2<Float>, hi: SIMD2<Float>) {
        var points = lamps.map { SIMD2($0.position.x, $0.position.z) }
        points += cameras.filter(\.hasPose).map { SIMD2($0.pose[12], $0.pose[14]) }
        for surface in surfaces { points += surface.positions.map { SIMD2($0.x, $0.z) } }
        guard var lo = points.first else { return (SIMD2(-1, -1), SIMD2(1, 1)) }
        var hi = lo
        for p in points { lo = pointwiseMin(lo, p); hi = pointwiseMax(hi, p) }
        let pad = max(0.25, (hi - lo).max() * 0.08)
        return (lo - pad, hi + pad)
    }

    var body: some View {
        GeometryReader { area in
            let box = bounds
            let scale = min(Float(area.size.width) / max(0.01, box.hi.x - box.lo.x),
                            Float(area.size.height) / max(0.01, box.hi.y - box.lo.y))
            let map: (Float, Float) -> CGPoint = { x, z in
                CGPoint(x: CGFloat((x - box.lo.x) * scale), y: CGFloat((z - box.lo.y) * scale))
            }
            Canvas { context, _ in
                var edges = Path()
                for surface in surfaces {
                    for t in stride(from: 0, to: surface.indices.count - 2, by: 3) {
                        let p = (0..<3).map { surface.positions[Int(surface.indices[t + $0])] }
                        edges.move(to: map(p[0].x, p[0].z))
                        edges.addLine(to: map(p[1].x, p[1].z))
                        edges.addLine(to: map(p[2].x, p[2].z))
                        edges.closeSubpath()
                    }
                }
                context.stroke(edges, with: .color(.secondary.opacity(0.6)), lineWidth: 0.5)
                for lamp in lamps {
                    let c = map(lamp.position.x, lamp.position.z)
                    context.fill(Path(ellipseIn: CGRect(x: c.x - 5, y: c.y - 5, width: 10, height: 10)), with: .color(.yellow))
                    context.draw(Text(lamp.name).font(.caption2), at: CGPoint(x: c.x, y: c.y - 12))
                }
                for camera in cameras where camera.hasPose {
                    // The camera looks along −Z of its pose: minus the third column.
                    let eye = map(camera.pose[12], camera.pose[14])
                    let forward = SIMD2(-camera.pose[8], -camera.pose[10])
                    let length = max(1e-4, (forward * forward).sum().squareRoot())
                    let tip = CGPoint(x: eye.x + CGFloat(forward.x / length) * 22, y: eye.y + CGFloat(forward.y / length) * 22)
                    var arrow = Path()
                    arrow.move(to: eye)
                    arrow.addLine(to: tip)
                    context.stroke(arrow, with: .color(.blue), lineWidth: 2)
                    context.fill(Path(ellipseIn: CGRect(x: eye.x - 4, y: eye.y - 4, width: 8, height: 8)), with: .color(.blue))
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { point in
                onTap?(Float(point.x) / scale + box.lo.x, Float(point.y) / scale + box.lo.y)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityIdentifier("plan")
    }
}
