import ARKit
import AVFoundation
import CompanionFormat
import CoreGraphics
import Foundation
import Observation

/// What this phone, or the replay source, can record.
struct Capabilities: Sendable, Equatable {
    var camera = false
    var raw = false
    var lidar = false
    var worldTracking = false
    var motion = false
    var maxBrackets = 0

    /// The names written to `device.capabilities` in a manifest.
    var names: [String] {
        [camera ? "camera" : nil, raw ? "raw" : nil, lidar ? "lidar" : nil,
         worldTracking ? "worldtracking" : nil].compactMap { $0 }
    }
}

struct BracketPlan: Sendable, Equatable {
    var count: Int
    /// Stops between neighbouring brackets.
    var stepEV: Double
    /// The longest side of the merged image in pixels.
    var mergedWidth: Int
}

/// One bracket after decoding: linear sensor values and the original file.
struct DecodedBracket: Sendable {
    var image: RadianceImage
    var seconds: Double
    var iso: Float
    var original: Data
    var fileExtension: String
}

/// Everything one press of Shoot produced, before the merge.
struct ShotInput: Sendable {
    var brackets: [DecodedBracket]
    /// The camera file without exposures, which the pipeline fills in from the brackets.
    var camera: ShotCamera
    /// False when the brackets came from a processed, tone-mapped format.
    var linear: Bool
}

/// Live values the Setup and Shoot screens show.
@MainActor @Observable final class PreviewState {
    /// A frame to draw when there is no camera layer (the replay source).
    var image: CGImage?
    /// Clipped pixels in red and black pixels in blue, over the frame.
    var overlay: CGImage?
    var clippedFraction = 0.0
    var locked = false
    /// Degrees away from level. Zero is level.
    var tiltDegrees = 0.0
    var steady = false
    var status = ""
}

/// The capture layer. The live source uses the camera, ARKit and the motion
/// sensors. The replay source feeds a recorded bundle through the same pipeline.
@MainActor protocol CaptureSource: AnyObject {
    var isReplay: Bool { get }
    var capabilities: Capabilities { get }
    var preview: PreviewState { get }
    /// The session behind a live camera layer, or nil when `preview.image` is drawn instead.
    var captureSession: AVCaptureSession? { get }
    var deviceModel: String { get }

    func start() async
    func stop()
    /// Locks focus and white balance at a point in the preview, 0…1 on both axes.
    func lock(at point: CGPoint) async throws
    func shoot(_ plan: BracketPlan) async throws -> ShotInput
    /// The world-tracking session behind the live room view, or nil for the replay source.
    var roomSession: ARSession? { get }
    /// Switches between the camera (false) and room tracking (true). They cannot share the camera.
    func setRoomTracking(_ on: Bool) async
    /// The room mesh scanned so far.
    func scanRoom() async throws -> [ScanAnchor]
}

struct SourceError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
