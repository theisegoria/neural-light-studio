import ARKit
import CompanionFormat
import RealityKit
import SwiftUI

extension PoseTracker {
    /// The mesh anchors of the current frame, copied out of ARKit's buffers.
    func meshAnchors() -> [ScanAnchor] {
        (session.currentFrame?.anchors ?? []).compactMap { $0 as? ARMeshAnchor }.map(Self.anchor)
    }

    static func anchor(_ anchor: ARMeshAnchor) -> ScanAnchor {
        let geometry = anchor.geometry, m = anchor.transform
        var positions = [SIMD3<Float>]()
        positions.reserveCapacity(geometry.vertices.count)
        let vertexBase = geometry.vertices.buffer.contents().advanced(by: geometry.vertices.offset)
        for i in 0..<geometry.vertices.count {
            let p = vertexBase.advanced(by: i * geometry.vertices.stride).assumingMemoryBound(to: (Float, Float, Float).self).pointee
            positions.append(SIMD3(p.0, p.1, p.2))
        }
        let faces = geometry.faces
        var indices = [UInt32]()
        indices.reserveCapacity(faces.count * 3)
        let faceBase = faces.buffer.contents()
        for i in 0..<(faces.count * faces.indexCountPerPrimitive) {
            let address = faceBase.advanced(by: i * faces.bytesPerIndex)
            indices.append(faces.bytesPerIndex == 2 ? UInt32(address.assumingMemoryBound(to: UInt16.self).pointee)
                                                    : address.assumingMemoryBound(to: UInt32.self).pointee)
        }
        var classes = [String](repeating: "none", count: faces.count)
        if let source = geometry.classification {
            let base = source.buffer.contents().advanced(by: source.offset)
            for i in 0..<min(faces.count, source.count) {
                let raw = Int(base.advanced(by: i * source.stride).assumingMemoryBound(to: UInt8.self).pointee)
                classes[i] = RoomScan.classNames.indices.contains(raw) ? RoomScan.classNames[raw] : "none"
            }
        }
        let columns = [m.columns.0, m.columns.1, m.columns.2, m.columns.3]
        return ScanAnchor(transform: columns.flatMap { [$0.x, $0.y, $0.z, $0.w] }, positions: positions,
                          indices: faces.indexCountPerPrimitive == 3 ? indices : [], classes: faces.indexCountPerPrimitive == 3 ? classes : [])
    }
}

/// The live camera with the scanned mesh drawn over it. A tap reports the point
/// of the room under the finger, which is how a lamp is placed.
struct RoomARView: UIViewRepresentable {
    let session: ARSession
    var onPlace: (SIMD3<Float>) -> Void

    final class Coordinator: NSObject {
        var onPlace: (SIMD3<Float>) -> Void
        weak var view: ARView?
        init(onPlace: @escaping (SIMD3<Float>) -> Void) { self.onPlace = onPlace }

        @MainActor @objc func tapped(_ gesture: UITapGestureRecognizer) {
            guard let view, let hit = view.raycast(from: gesture.location(in: view), allowing: .estimatedPlane, alignment: .any).first else { return }
            let p = hit.worldTransform.columns.3
            onPlace(SIMD3(p.x, p.y, p.z))
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(onPlace: onPlace) }

    func makeUIView(context: Context) -> ARView {
        let view = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)
        view.session = session
        view.debugOptions.insert(.showSceneUnderstanding)
        view.addGestureRecognizer(UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped(_:))))
        context.coordinator.view = view
        return view
    }

    func updateUIView(_ view: ARView, context: Context) { context.coordinator.onPlace = onPlace }
}
