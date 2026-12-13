import ARKit
import Foundation

/// The camera's place in the room, read from a world-tracking frame.
struct TrackedPose: Sendable {
    /// Camera-to-world, column-major, metres.
    var pose: [Float]
    /// fx, fy, cx, cy in pixels of `resolution`.
    var intrinsics: [Float]
    var resolution: [Int]
}

/// One ARKit world-tracking session for the room scan and for the pose of each
/// shot. ARKit and the photo camera cannot run at once, so the session is paused
/// while a bracket is shot and resumed to read the pose of the still phone.
@MainActor final class PoseTracker {
    let session = ARSession()
    private(set) var hasRun = false
    private(set) var running = false

    static var isSupported: Bool { ARWorldTrackingConfiguration.isSupported }
    static var supportsMesh: Bool { ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification) }

    func run() {
        guard Self.isSupported, !running else { return }
        let configuration = ARWorldTrackingConfiguration()
        configuration.worldAlignment = .gravity
        if Self.supportsMesh { configuration.sceneReconstruction = .meshWithClassification }
        // No reset options: resuming keeps the world origin, so the mesh and every pose share one frame.
        session.run(configuration)
        hasRun = true
        running = true
    }

    func pause() {
        guard running else { return }
        session.pause()
        running = false
    }

    /// Resumes tracking, waits until ARKit has relocalised, and returns the pose.
    /// Returns nil if tracking does not become normal within the timeout.
    func readPose(timeout: Duration = .seconds(6)) async -> TrackedPose? {
        guard Self.isSupported else { return nil }
        let wasRunning = running
        run()
        defer { if !wasRunning { pause() } }
        let deadline = ContinuousClock.now + timeout
        var stable = 0
        while ContinuousClock.now < deadline {
            if let frame = session.currentFrame, case .normal = frame.camera.trackingState {
                stable += 1
                // A few normal frames in a row, so a pose from before relocalisation is not used.
                if stable >= 5 { return Self.pose(frame.camera) }
            } else { stable = 0 }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    static func pose(_ camera: ARCamera) -> TrackedPose {
        let m = camera.transform, k = camera.intrinsics
        let columns = [m.columns.0, m.columns.1, m.columns.2, m.columns.3]
        return TrackedPose(pose: columns.flatMap { [$0.x, $0.y, $0.z, $0.w] },
                           intrinsics: [k.columns.0.x, k.columns.1.y, k.columns.2.x, k.columns.2.y],
                           resolution: [Int(camera.imageResolution.width), Int(camera.imageResolution.height)])
    }
}
