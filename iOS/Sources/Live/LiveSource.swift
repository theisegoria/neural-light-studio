import ARKit
import AVFoundation
import CompanionFormat
import Foundation

/// The phone's own sensors: bracketed RAW photos, the motion sensors, and ARKit
/// for the camera pose and the room mesh.
@MainActor final class LiveSource: CaptureSource {
    let isReplay = false
    let preview = PreviewState()
    private(set) var capabilities = Capabilities()
    private let camera = BracketCamera()
    private let motion = MotionMonitor()
    let tracker = PoseTracker()
    private var prepared = false
    private var roomTracking = false

    static var isAvailable: Bool { BracketCamera.backCamera != nil }

    var captureSession: AVCaptureSession? { roomTracking ? nil : camera.session }
    var roomSession: ARSession? { roomTracking ? tracker.session : nil }

    var deviceModel: String {
        var size = 0
        sysctlbyname("hw.machine", nil, &size, nil, 0)
        var bytes = [UInt8](repeating: 0, count: max(1, size))
        sysctlbyname("hw.machine", &bytes, &size, nil, 0)
        return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }

    init() {
        capabilities = Capabilities(camera: Self.isAvailable, raw: false, lidar: PoseTracker.supportsMesh,
                                    worldTracking: PoseTracker.isSupported, motion: motion.isAvailable, maxBrackets: 1)
    }

    func start() async {
        guard Self.isAvailable, !roomTracking else { return }
        do {
            if !prepared {
                try await camera.prepare()
                let preview = preview
                camera.onClipping = { image, fraction in
                    Task { @MainActor in
                        preview.overlay = image
                        preview.clippedFraction = fraction
                    }
                }
                prepared = true
            }
            camera.start()
            let support = await camera.rawSupport()
            capabilities.raw = support.raw
            capabilities.maxBrackets = max(1, support.maxBrackets)
            preview.status = support.raw ? "Camera ready: RAW brackets." : "Camera ready: no RAW on this camera, shots will not be linear."
        } catch { preview.status = error.localizedDescription }
        motion.start { [preview] tilt, steady in
            preview.tiltDegrees = tilt
            preview.steady = steady
        }
    }

    func stop() {
        camera.stop()
        motion.stop()
    }

    func lock(at point: CGPoint) async throws {
        try await camera.lock(at: point)
        preview.locked = true
    }

    func setRoomTracking(_ on: Bool) async {
        guard PoseTracker.isSupported, on != roomTracking else { return }
        roomTracking = on
        if on {
            camera.stop()
            tracker.run()
        } else { tracker.pause() }
    }

    func shoot(_ plan: BracketPlan) async throws -> ShotInput {
        guard prepared else { throw SourceError("The camera is not ready yet.") }
        let (captured, state) = try await camera.capture(count: plan.count, stepEV: plan.stepEV)
        // The phone is on a tripod, so its pose just after the bracket is its pose during it.
        var tracked: TrackedPose?
        if tracker.hasRun {
            camera.stop()
            preview.status = "Reading the camera position…"
            tracked = await tracker.readPose()
            camera.start()
        }
        let width = plan.mergedWidth
        let decoded = try await Task.detached(priority: .userInitiated) {
            try captured.map { bracket in
                DecodedBracket(image: try RawDecoder.decode(bracket, maxWidth: width), seconds: bracket.seconds, iso: bracket.iso,
                               original: bracket.data, fileExtension: bracket.isRaw ? "dng" : "heic")
            }
        }.value
        guard let first = decoded.first else { throw SourceError("The camera returned no brackets.") }
        let size = [first.image.width, first.image.height]
        let lens = ShotCamera.Lens(device: state.deviceType, aperture: state.aperture, lensPosition: state.lensPosition,
                                   stabilization: state.stabilization)
        let linear = captured.allSatisfy(\.isRaw)
        let file: ShotCamera
        if let tracked {
            // ARKit's intrinsics are for its own video frame. Both come from the same
            // sensor in the same orientation, so they scale to the merged image.
            file = ShotCamera(imageSize: tracked.resolution, intrinsics: tracked.intrinsics, pose: tracked.pose,
                              poseSource: "ARFrame.camera.transform", exposureTimes: [1], iso: [100],
                              whiteBalanceGains: state.whiteBalanceGains, lens: lens, rawFormat: linear ? "bayer" : "processed")
                .scaled(width: size[0], height: size[1])
            preview.status = "Shot with a tracked camera position."
        } else {
            // No tracking: intrinsics from the format's field of view, and no pose.
            let focal = Float(size[0]) / 2 / tan(state.fieldOfView * .pi / 360)
            file = ShotCamera(imageSize: size, intrinsics: [focal, focal, Float(size[0]) / 2, Float(size[1]) / 2],
                              pose: [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1], poseSource: "none", exposureTimes: [1], iso: [100],
                              whiteBalanceGains: state.whiteBalanceGains, lens: lens, rawFormat: linear ? "bayer" : "processed")
            preview.status = tracker.hasRun ? "Shot without a camera position: tracking did not recover."
                : "Shot without a camera position: open Room once to start tracking."
        }
        return ShotInput(brackets: decoded, camera: file, linear: linear)
    }

    func scanRoom() async throws -> [ScanAnchor] {
        guard PoseTracker.supportsMesh else { throw SourceError("This iPhone has no LiDAR scanner.") }
        guard tracker.running else { throw SourceError("Open the Room tab and move around the room first.") }
        return tracker.meshAnchors()
    }
}
