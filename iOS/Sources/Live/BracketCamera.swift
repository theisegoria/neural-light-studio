@preconcurrency import AVFoundation
import CoreGraphics
import Foundation

/// One photo of a bracket as the camera delivered it.
struct CapturedBracket: Sendable {
    var data: Data
    var seconds: Double
    var iso: Float
    var isRaw: Bool
}

/// What was locked on the camera when a bracket was shot.
struct CameraState: Sendable {
    var whiteBalanceGains: [Float]
    var aperture: Float
    var lensPosition: Float
    var deviceType: String
    /// Horizontal field of view of the active format in degrees.
    var fieldOfView: Float
    var stabilization: String
}

/// The back wide camera with manual exposure brackets. All session work runs on
/// one serial queue, which is what makes the unchecked Sendable conformance safe.
final class BracketCamera: NSObject, @unchecked Sendable, AVCaptureVideoDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "light-reference.camera")
    private let photo = AVCapturePhotoOutput()
    private let video = AVCaptureVideoDataOutput()
    private var device: AVCaptureDevice?
    private var configured = false
    private var collectors: [Int64: BracketCollector] = [:]
    private var lastOverlay = Date.distantPast
    /// Called on the camera queue with a clipped-pixel mask and the clipped fraction.
    var onClipping: (@Sendable (CGImage?, Double) -> Void)?

    static var backCamera: AVCaptureDevice? {
        AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
    }

    /// Asks for camera access if needed and builds the session once.
    func prepare() async throws {
        guard await AVCaptureDevice.requestAccess(for: .video) else {
            throw SourceError("Camera access is off. Turn it on in Settings to photograph a room.")
        }
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            queue.async {
                do { try self.configure(); done.resume() } catch { done.resume(throwing: error) }
            }
        }
    }

    private func configure() throws {
        guard !configured else { return }
        guard let camera = Self.backCamera else { throw SourceError("This device has no back camera.") }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.sessionPreset = .photo
        let input = try AVCaptureDeviceInput(device: camera)
        guard session.canAddInput(input), session.canAddOutput(photo), session.canAddOutput(video) else {
            throw SourceError("The camera session could not be set up.")
        }
        session.addInput(input)
        session.addOutput(photo)
        video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
        video.alwaysDiscardsLateVideoFrames = true
        video.setSampleBufferDelegate(self, queue: queue)
        session.addOutput(video)
        // Honour the manual exposures exactly: no multi-frame fusion.
        photo.maxPhotoQualityPrioritization = .speed
        device = camera
        configured = true
    }

    func start() { queue.async { if self.configured, !self.session.isRunning { self.session.startRunning() } } }
    func stop() { queue.async { if self.session.isRunning { self.session.stopRunning() } } }

    /// True when the photo output offers a Bayer RAW format, and its bracket limit.
    func rawSupport() async -> (raw: Bool, maxBrackets: Int) {
        await withCheckedContinuation { done in
            queue.async {
                let raw = self.photo.availableRawPhotoPixelFormatTypes.contains { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }
                done.resume(returning: (raw, self.photo.maxBracketedCapturePhotoCount))
            }
        }
    }

    /// Focuses and meters once at the point, then locks focus, exposure and white balance.
    func lock(at point: CGPoint) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            queue.async {
                guard let device = self.device else { done.resume(throwing: SourceError("The camera is not running.")); return }
                do {
                    try device.lockForConfiguration()
                    if device.isFocusPointOfInterestSupported { device.focusPointOfInterest = point }
                    if device.isFocusModeSupported(.autoFocus) { device.focusMode = .autoFocus }
                    if device.isExposurePointOfInterestSupported { device.exposurePointOfInterest = point }
                    if device.isExposureModeSupported(.autoExpose) { device.exposureMode = .autoExpose }
                    device.unlockForConfiguration()
                    done.resume()
                } catch { done.resume(throwing: error) }
            }
        }
        // Give the one-shot focus and metering time to settle before locking.
        try await Task.sleep(for: .milliseconds(900))
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            queue.async {
                guard let device = self.device else { done.resume(throwing: SourceError("The camera is not running.")); return }
                do {
                    try device.lockForConfiguration()
                    if device.isFocusModeSupported(.locked) { device.focusMode = .locked }
                    if device.isExposureModeSupported(.locked) { device.exposureMode = .locked }
                    if device.isWhiteBalanceModeSupported(.locked) { device.whiteBalanceMode = .locked }
                    device.unlockForConfiguration()
                    done.resume()
                } catch { done.resume(throwing: error) }
            }
        }
    }

    /// The exposures of a bracket around the metered one. ISO stays at the sensor
    /// minimum and only the time changes, until the time limit forces the ISO up.
    static func exposures(count: Int, stepEV: Double, meteredSeconds: Double, meteredISO: Float,
                          minSeconds: Double, maxSeconds: Double, minISO: Float, maxISO: Float) -> [(seconds: Double, iso: Float)] {
        let middle = meteredSeconds * Double(meteredISO / minISO)
        return (0..<count).map { k in
            let wanted = middle * pow(2, stepEV * (Double(k) - Double(count - 1) / 2))
            let seconds = min(max(wanted, minSeconds), maxSeconds)
            let iso = min(maxISO, max(minISO, minISO * Float(wanted / seconds)))
            return (seconds, iso)
        }
    }

    func capture(count: Int, stepEV: Double) async throws -> (brackets: [CapturedBracket], state: CameraState) {
        try await withCheckedThrowingContinuation { done in
            queue.async {
                guard let device = self.device, self.session.isRunning else {
                    done.resume(throwing: SourceError("The camera is not running."))
                    return
                }
                let format = device.activeFormat
                let number = max(1, min(count, self.photo.maxBracketedCapturePhotoCount))
                let plan = Self.exposures(count: number, stepEV: stepEV, meteredSeconds: device.exposureDuration.seconds,
                                          meteredISO: device.iso, minSeconds: format.minExposureDuration.seconds,
                                          maxSeconds: format.maxExposureDuration.seconds, minISO: format.minISO, maxISO: format.maxISO)
                let steps = plan.map {
                    AVCaptureManualExposureBracketedStillImageSettings.manualExposureSettings(
                        exposureDuration: CMTime(seconds: $0.seconds, preferredTimescale: 1_000_000), iso: $0.iso)
                }
                let rawType = self.photo.availableRawPhotoPixelFormatTypes.first { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }
                let settings: AVCapturePhotoBracketSettings
                if let rawType {
                    settings = AVCapturePhotoBracketSettings(rawPixelFormatType: rawType, processedFormat: nil, bracketedSettings: steps)
                } else {
                    settings = AVCapturePhotoBracketSettings(rawPixelFormatType: 0, processedFormat: [AVVideoCodecKey: AVVideoCodecType.hevc],
                                                             bracketedSettings: steps)
                }
                // Lens stabilization moves the lens between brackets, so it stays off.
                settings.isLensStabilizationEnabled = false
                settings.photoQualityPrioritization = .speed
                let gains = device.deviceWhiteBalanceGains
                let state = CameraState(whiteBalanceGains: [gains.redGain, gains.greenGain, gains.blueGain],
                                        aperture: device.lensAperture, lensPosition: device.lensPosition,
                                        deviceType: device.deviceType.rawValue, fieldOfView: format.videoFieldOfView,
                                        stabilization: "off")
                let id = settings.uniqueID
                let collector = BracketCollector(isRaw: rawType != nil, expected: number) { result in
                    self.queue.async { self.collectors[id] = nil }
                    done.resume(with: result.map { ($0, state) })
                }
                self.collectors[id] = collector
                self.photo.capturePhoto(with: settings, delegate: collector)
            }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let onClipping, Date().timeIntervalSince(lastOverlay) > 0.2,
              let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastOverlay = Date()
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return }
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0), height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let luma = base.assumingMemoryBound(to: UInt8.self)
        // A coarse mask is enough to show where the preview clips.
        let columns = 96, rows = max(1, columns * height / max(1, width))
        var mask = [UInt8](repeating: 0, count: columns * rows * 4), clipped = 0
        for y in 0..<rows {
            for x in 0..<columns {
                let value = luma[(y * height / rows) * rowBytes + x * width / columns]
                if value >= 250 {
                    mask[(y * columns + x) * 4] = 255
                    mask[(y * columns + x) * 4 + 3] = 255
                    clipped += 1
                } else if value <= 3 {
                    mask[(y * columns + x) * 4 + 2] = 255
                    mask[(y * columns + x) * 4 + 3] = 255
                }
            }
        }
        onClipping(RadianceRenderer.cgImage(mask, width: columns, height: rows, alpha: .premultipliedLast),
                   Double(clipped) / Double(columns * rows))
    }
}

/// Gathers the photos of one bracketed capture. The photo output calls it serially.
private final class BracketCollector: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    private let isRaw: Bool
    private let expected: Int
    private let finish: (Result<[CapturedBracket], Error>) -> Void
    private var brackets: [CapturedBracket] = []
    private var failure: Error?

    init(isRaw: Bool, expected: Int, finish: @escaping (Result<[CapturedBracket], Error>) -> Void) {
        self.isRaw = isRaw; self.expected = expected; self.finish = finish
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error { failure = error; return }
        guard let data = photo.fileDataRepresentation(),
              let step = photo.bracketSettings as? AVCaptureManualExposureBracketedStillImageSettings else {
            failure = SourceError("A bracket came back without image data.")
            return
        }
        brackets.append(CapturedBracket(data: data, seconds: step.exposureDuration.seconds, iso: step.iso, isRaw: isRaw))
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        if let error = error ?? failure { finish(.failure(error)) }
        else if brackets.count != expected { finish(.failure(SourceError("The camera returned \(brackets.count) of \(expected) brackets."))) }
        else { finish(.success(brackets)) }
    }
}
