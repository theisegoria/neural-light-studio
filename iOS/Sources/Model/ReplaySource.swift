import ARKit
import AVFoundation
import CompanionFormat
import CoreGraphics
import Foundation

/// A failed replay must stay offline even when the view starts the source
/// automatically or switches to the room tab.
@MainActor final class UnavailableReplaySource: CaptureSource {
    let isReplay = true
    let deviceModel = "Replay"
    let capabilities = Capabilities()
    let preview = PreviewState()
    let captureSession: AVCaptureSession? = nil
    let roomSession: ARSession? = nil
    private let failure = SourceError("The replay fixture is missing or unreadable. Camera and room tracking are off.")

    init() { preview.status = failure.message }

    func start() async {}
    func stop() {}
    func setRoomTracking(_ on: Bool) async {}
    func lock(at point: CGPoint) async throws { throw failure }
    func shoot(_ plan: BracketPlan) async throws -> ShotInput { throw failure }
    func scanRoom() async throws -> [ScanAnchor] { throw failure }
}

/// Reads a recorded bundle and returns its brackets, camera and room as if they
/// had just been captured. The simulator and every automated test use it.
@MainActor final class ReplaySource: CaptureSource {
    let isReplay = true
    let preview = PreviewState()
    let captureSession: AVCaptureSession? = nil
    let deviceModel = "Replay"
    private(set) var capabilities = Capabilities()
    private let bundle: CaptureBundle
    private let shot: String
    private var brackets: [DecodedBracket] = []
    private var camera: ShotCamera

    /// The fixture bundle shipped in the app's resources.
    static func fixtureURL() -> URL? {
        Bundle.main.url(forResource: "Sample", withExtension: CaptureBundle.fileExtension)
    }

    init(bundle: CaptureBundle) throws {
        self.bundle = bundle
        guard let first = LightReferenceInfo.shots(bundle.manifest).first else {
            throw SourceError("The replay bundle has no shot.")
        }
        shot = first
        camera = try ShotCamera(bundle.data(LightReferenceInfo.cameraPath(first)))
        let files = bundle.manifest.files(role: CaptureBundle.Role.raw)
            .filter { $0.path.hasPrefix("shots/\(first)/") && $0.path.hasSuffix(".f32") }
            .sorted { $0.path < $1.path }
        guard files.count == camera.exposureTimes.count, !files.isEmpty else {
            throw SourceError("The replay bundle needs one linear bracket per exposure.")
        }
        for (k, file) in files.enumerated() {
            let data = try bundle.data(file.path)
            brackets.append(DecodedBracket(image: try RadianceImage(data), seconds: camera.exposureTimes[k],
                                           iso: camera.iso[k], original: data, fileExtension: "f32"))
        }
        capabilities = Capabilities(camera: false, raw: false, lidar: false, worldTracking: false,
                                    motion: false, maxBrackets: brackets.count)
    }

    func start() async {
        let radiance = try? RadianceImage(bundle.data(LightReferenceInfo.radiancePath(shot)))
        if let radiance {
            preview.image = RadianceRenderer.image(radiance, exposureEV: -2, showFlags: false)
            preview.overlay = RadianceRenderer.flagOverlay(radiance)
            preview.clippedFraction = RadianceRenderer.fraction(radiance, flag: RadianceImage.Flag.clipped)
        }
        preview.tiltDegrees = 0
        preview.steady = true
        preview.status = "Replay source: recorded fixture, no camera."
    }

    func stop() {}

    func lock(at point: CGPoint) async throws { preview.locked = true }

    func shoot(_ plan: BracketPlan) async throws -> ShotInput {
        guard (1...brackets.count).contains(plan.count) else {
            throw SourceError("The replay bundle has \(brackets.count) brackets.")
        }
        // Keep the longest and shortest so a smaller bracket count still spans the range.
        let chosen = plan.count == brackets.count ? Array(brackets.indices)
            : plan.count == 1 ? [brackets.count / 2] : [0, brackets.count - 1]
        var file = camera
        file.poseSource = "replay"
        return ShotInput(brackets: chosen.map { brackets[$0] }, camera: file, linear: true)
    }

    let roomSession: ARSession? = nil
    func setRoomTracking(_ on: Bool) async {}

    func scanRoom() async throws -> [ScanAnchor] {
        guard bundle.manifest.file(LightReferenceInfo.roomPath) != nil else { return [] }
        return try RoomGLTF.readRoom(bundle.data(LightReferenceInfo.roomPath)).map { surface in
            ScanAnchor(positions: surface.positions, indices: surface.indices,
                       classes: [String](repeating: surface.name, count: surface.triangleCount))
        }
    }

    /// The lamps recorded with the bundle, for the lamp list.
    func recordedLamps() -> [Lamp] {
        guard bundle.manifest.file(LightReferenceInfo.lightsPath) != nil,
              let data = try? bundle.data(LightReferenceInfo.lightsPath) else { return [] }
        return (try? RoomGLTF.readLamps(data)) ?? []
    }
}
