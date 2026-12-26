import CompanionFormat
import CompanionLink
import Foundation
import Observation
import UIKit

struct LampEntry: Identifiable, Equatable {
    let id = UUID()
    var name: String
    var isOn = true
    /// World position in metres, once placed in the room.
    var position: SIMD3<Float>?
    var color = SIMD3<Float>(repeating: 1)
}

struct ShotSummary: Identifiable, Equatable, Sendable {
    let id: String
    // Shot numbers restart at 01 in every capture. SwiftUI uses this local
    // identity to discard a prior image without comparing millions of floats.
    let previewID = UUID()
    let radiance: RadianceImage
    var camera: ShotCamera
    var lampsOn: [String]
    var linear: Bool
}

/// What the Review screen shows: the capture in progress or one from the library.
struct CaptureContent: Equatable, Sendable {
    var title: String
    var shots: [ShotSummary] = []
    var room: [RoomSurface] = []
    var lamps: [Lamp] = []
    var grayCard: LightReferenceInfo.GrayCard?

    init(title: String) { self.title = title }

    init(reviewing selected: StoredCapture) throws {
        // Files can replace a take between the library row check and this read.
        guard let url = try? selected.checkedURL() else {
            throw CaptureError("The library changed. Review the captures and try again.")
        }
        let bundle = try CaptureBundle(url: url)
        guard bundle.manifestSHA256 == selected.manifestSHA256 else {
            throw CaptureError("The capture changed. Select it again in the Library.")
        }
        title = selected.url.deletingPathExtension().lastPathComponent
        let manifest = bundle.manifest
        for shot in LightReferenceInfo.shots(manifest) {
            try Task.checkCancellation()
            shots.append(ShotSummary(id: shot, radiance: try RadianceImage(bundle.data(LightReferenceInfo.radiancePath(shot))),
                                     camera: try ShotCamera(bundle.data(LightReferenceInfo.cameraPath(shot))),
                                     lampsOn: manifest.studio.lampsOn[shot] ?? [], linear: manifest.studio.linear ?? true))
        }
        if manifest.file(LightReferenceInfo.roomPath) != nil {
            room = try RoomGLTF.readRoom(bundle.data(LightReferenceInfo.roomPath))
        }
        if manifest.file(LightReferenceInfo.lightsPath) != nil {
            lamps = try RoomGLTF.readLamps(bundle.data(LightReferenceInfo.lightsPath))
        }
        grayCard = manifest.studio.grayCard
    }
}

/// Each tap has a separate lifetime, including a retry of the same library row.
struct ReviewRequest: Sendable {
    let id = UUID()
    let capture: StoredCapture

    // The bundle reader checks cancellation as it hashes each MiB of RAW data.
    @concurrent func read(using reader: @Sendable (StoredCapture) throws -> CaptureContent) async throws -> CaptureContent {
        try Task.checkCancellation()
        let content = try reader(capture)
        try Task.checkCancellation()
        return content
    }
}

struct CaptureSettings: Equatable {
    var bracketCount = 3
    var stepEV = 2.0
    var mergedWidth = 1024

    static func load(_ defaults: UserDefaults) -> CaptureSettings {
        var settings = CaptureSettings()
        if defaults.object(forKey: "bracketCount") != nil { settings.bracketCount = defaults.integer(forKey: "bracketCount") }
        if defaults.object(forKey: "stepEV") != nil { settings.stepEV = defaults.double(forKey: "stepEV") }
        if defaults.object(forKey: "mergedWidth") != nil { settings.mergedWidth = defaults.integer(forKey: "mergedWidth") }
        return settings
    }

    func save(_ defaults: UserDefaults) {
        defaults.set(bracketCount, forKey: "bracketCount")
        defaults.set(stepEV, forKey: "stepEV")
        defaults.set(mergedWidth, forKey: "mergedWidth")
    }
}

@MainActor @Observable final class AppModel {
    let source: any CaptureSource
    let store: CaptureStore
    let link: PhoneLink
    private let preferences: UserDefaults?
    var settings: CaptureSettings { didSet { if let preferences { settings.save(preferences) } } }
    var firstRunDone: Bool { didSet { preferences?.set(firstRunDone, forKey: "firstRunDone") } }

    var lamps: [LampEntry] = []
    /// The capture being made. Its files are in `draftFolder` until it is saved.
    var draft = CaptureContent(title: "New capture")
    var surfaceColors: [String: SIMD3<Float>] = [:]
    var notes = ""
    /// A library capture opened for review, or nil to review the draft.
    private var review: (source: StoredCapture, content: CaptureContent)?
    private(set) var opening: ReviewRequest?
    var opened: CaptureContent? {
        guard let review, store.captures.contains(review.source) else { return nil }
        return review.content
    }
    var reviewID: String? { opened == nil ? nil : review?.source.id }
    func closeReview() {
        opening = nil
        review = nil
    }
    var busy = false
    var message: String?
    private var draftFolder: URL?
    private var entries: [(path: String, role: String)] = []
    private var anyNonLinear = false
    let captureByteLimit: Int
    private(set) var shotBytes = 0
    @ObservationIgnored private var roomBytes: Int? = 0

    init(source: any CaptureSource, store: CaptureStore, captureByteLimit: Int = CaptureBundle.maximumBytes,
         preferences: UserDefaults? = nil, link: PhoneLink = PhoneLink(store: MemorySecretStore())) {
        self.source = source
        self.store = store
        self.link = link
        self.preferences = preferences
        self.captureByteLimit = min(CaptureBundle.maximumBytes, max(1, captureByteLimit))
        settings = preferences.map(CaptureSettings.load) ?? CaptureSettings()
        firstRunDone = preferences?.bool(forKey: "firstRunDone") ?? false
    }

    static func launch() -> AppModel {
        // Hosted unit tests start the application before constructing their
        // own models. Keep that launch out of the normal library as well.
        let process = ProcessInfo.processInfo
        if process.environment["XCTestConfigurationFilePath"] != nil || process.environment["XCTestBundlePath"] != nil {
            return launch(arguments: ["-replay", "-resetState"])
        }
        return launch(arguments: process.arguments)
    }

    /// Choose the session's storage before selecting a source. Reset never
    /// opens the normal library or Keychain, even on the missing-fixture path.
    static func launch(arguments: [String], defaults: UserDefaults? = nil, link: PhoneLink? = nil,
                       libraryRoot: URL? = nil, fixtureURL: @MainActor () -> URL? = ReplaySource.fixtureURL) -> AppModel {
        let reset = arguments.contains("-resetState")
        let root = reset
            ? FileManager.default.temporaryDirectory.appendingPathComponent("LightTest-" + UUID().uuidString, isDirectory: true)
            : libraryRoot
        let store = CaptureStore(root: root)
        let preferences = reset ? nil : (defaults ?? UserDefaults.standard)
        let sessionLink = reset ? PhoneLink(store: MemorySecretStore()) : (link ?? PhoneLink())
        func session(_ source: any CaptureSource) -> AppModel {
            AppModel(source: source, store: store, preferences: preferences, link: sessionLink)
        }
        let wantsReplay = arguments.contains("-replay") || !LiveSource.isAvailable
        if !wantsReplay { return session(LiveSource()) }
        if let url = fixtureURL(), let bundle = try? CaptureBundle(url: url),
           let replay = try? ReplaySource(bundle: bundle) {
            let model = session(replay)
            model.lamps = replay.recordedLamps().map { LampEntry(name: $0.name, position: $0.position, color: $0.color) }
            _ = try? store.importCopy(of: bundle, name: "Sample")
            return model
        }
        let model = session(UnavailableReplaySource())
        model.message = model.source.preview.status
        return model
    }

    var content: CaptureContent { opened ?? draft }
    var maxBrackets: Int { max(1, source.capabilities.maxBrackets) }
    var plan: BracketPlan {
        BracketPlan(count: min(settings.bracketCount, maxBrackets), stepEV: settings.stepEV, mergedWidth: settings.mergedWidth)
    }

    func addLamp(named name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...63).contains(trimmed.utf8.count), !lamps.contains(where: { $0.name == trimmed }) else {
            message = "Give each lamp a different name of up to 63 bytes."
            return
        }
        lamps.append(LampEntry(name: trimmed))
    }

    private func folder() throws -> URL {
        if let draftFolder { return draftFolder }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("draft-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        draftFolder = url
        return url
    }

    func shoot() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let litLamps = lamps.filter(\.isOn).map(\.name)
            let input = try await source.shoot(plan)
            let name = LightReferenceInfo.shotName(draft.shots.count + 1)
            let directory = try folder()
            let room = draft.room, cachedRoomBytes = roomBytes, lights = placedLamps
            let remaining = captureByteLimit - shotBytes
            let (output, meshBytes) = try await Task.detached(priority: .userInitiated) {
                let meshBytes = try cachedRoomBytes ?? RoomGLTF.room(room).count
                let lightBytes = lights.isEmpty ? 0 : try RoomGLTF.lights(lights).count
                let shot = try ShotPipeline.assemble(input, shot: name, into: directory,
                                                     remainingBytes: remaining - meshBytes - lightBytes)
                return (shot, meshBytes)
            }.value
            if cachedRoomBytes == nil, room == draft.room { roomBytes = meshBytes }
            shotBytes += output.bytes
            entries += output.entries
            anyNonLinear = anyNonLinear || !output.linear
            draft.shots.append(ShotSummary(id: name, radiance: output.radiance, camera: output.camera,
                                           lampsOn: litLamps, linear: output.linear))
            closeReview()
            message = output.linear ? "Shot \(name) merged from \(input.brackets.count) brackets."
                : "Shot \(name) is from a processed format and is not linear."
        } catch { message = error.localizedDescription }
    }

    func scanRoom() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let anchors = try await source.scanRoom()
            let colors = surfaceColors, lights = placedLamps
            let remaining = captureByteLimit - shotBytes
            let (result, meshBytes) = try await Task.detached(priority: .userInitiated) {
                let result = try RoomScan.merge(anchors, colors: colors)
                let meshBytes = result.surfaces.isEmpty ? 0 : try RoomGLTF.room(result.surfaces).count
                let lightBytes = lights.isEmpty ? 0 : try RoomGLTF.lights(lights).count
                guard meshBytes <= remaining - lightBytes else {
                    throw SourceError("This room would exceed the capture size limit. The draft is unchanged. Save your shots before scanning again.")
                }
                return (result, meshBytes)
            }.value
            roomBytes = meshBytes
            draft.room = result.surfaces
            closeReview()
            message = "Room: \(result.triangles) triangles from \(result.sourceTriangles), cells of \(String(format: "%.0f", result.cellSize * 100)) cm."
        } catch { message = error.localizedDescription }
    }

    func setBaseColor(_ color: SIMD3<Float>, for surface: String) {
        surfaceColors[surface] = color
        for i in draft.room.indices where draft.room[i].name == surface {
            draft.room[i].baseColor = color
            roomBytes = nil
        }
    }

    func setGrayCard(shot: String, rgb: SIMD3<Float>) {
        draft.grayCard = .init(shot: shot, rgb: [rgb.x, rgb.y, rgb.z])
    }

    var placedLamps: [Lamp] {
        lamps.compactMap { lamp in lamp.position.map { Lamp(name: lamp.name, position: $0, color: lamp.color) } }
    }

    /// Seals the draft into a bundle and moves it into the library.
    func saveCapture(now: Date = Date()) {
        guard !busy else { return }
        guard !draft.shots.isEmpty else { message = "Take at least one shot first."; return }
        do {
            let directory = try folder()
            var all = entries
            // The store adopts the entire private draft. A failed save can
            // leave generated geometry that the user has since removed.
            func stage(_ bytes: Data?, path: String, role: String) throws {
                let file = directory.appendingPathComponent(path)
                if let bytes {
                    try bytes.write(to: file, options: .atomic)
                    all.append((path, role))
                } else if FileManager.default.fileExists(atPath: file.path) {
                    let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    guard info.isRegularFile == true, info.isSymbolicLink == false else {
                        throw CaptureError("The draft changed. Check \(path) before saving.")
                    }
                    try FileManager.default.removeItem(at: file)
                }
            }
            let placed = placedLamps
            try stage(draft.room.isEmpty ? nil : RoomGLTF.room(draft.room),
                      path: LightReferenceInfo.roomPath, role: CaptureBundle.Role.geometry)
            try stage(placed.isEmpty ? nil : RoomGLTF.lights(placed),
                      path: LightReferenceInfo.lightsPath, role: CaptureBundle.Role.lights)
            let info = Bundle.main.infoDictionary ?? [:]
            let trimmed = notes.trimmingCharacters(in: .whitespacesAndNewlines)
            let colors = draft.room.isEmpty ? nil : Dictionary(draft.room.map { ($0.name, [$0.baseColor.x, $0.baseColor.y, $0.baseColor.z]) },
                                                                uniquingKeysWith: { first, _ in first })
            let studio = LightReferenceInfo(
                lampsOn: Dictionary(uniqueKeysWithValues: draft.shots.map { ($0.id, $0.lampsOn) }),
                notes: trimmed.isEmpty ? nil : trimmed, linear: !anyNonLinear, grayCard: draft.grayCard, surfaceColors: colors)
            let manifest = CaptureManifest(
                captureId: UUID(), createdAt: now,
                app: .init(name: "Light Reference", version: info["CFBundleShortVersionString"] as? String ?? "0",
                           build: info["CFBundleVersion"] as? String ?? "0"),
                device: .init(model: source.deviceModel, systemVersion: UIDevice.current.systemVersion,
                              capabilities: source.capabilities.names),
                clock: .init(source: source.isReplay ? "replay" : "ARFrame.timestamp", unit: "s"),
                notes: trimmed.isEmpty ? nil : trimmed, studio: studio)
            let sealed = try CaptureBundle.seal(directory, entries: all, manifest: manifest)
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyyMMdd-HHmmss"
            let stored = try store.adopt(sealed, name: "Room-" + formatter.string(from: now)) { _ in
                resetDraft()
            }
            message = "Saved \(stored.url.lastPathComponent)."
        } catch { message = error.localizedDescription }
    }

    func discardDraft() {
        guard !busy else { return }
        if let draftFolder { try? FileManager.default.removeItem(at: draftFolder) }
        resetDraft()
    }

    private func resetDraft() {
        draftFolder = nil
        entries = []
        shotBytes = 0
        roomBytes = 0
        anyNonLinear = false
        notes = ""
        surfaceColors = [:]
        draft = CaptureContent(title: "New capture")
    }

    @discardableResult func requestReview(_ capture: StoredCapture) -> ReviewRequest {
        let request = ReviewRequest(capture: capture)
        review = nil
        opening = request
        return request
    }

    func cancelOpening() { opening = nil }

    /// Publish only the current selection. A cancelled request must leave any
    /// later selection, its progress indicator and its error message alone.
    func open(_ request: ReviewRequest,
              using reader: @Sendable (StoredCapture) throws -> CaptureContent = { try CaptureContent(reviewing: $0) }) async throws -> Bool {
        guard opening?.id == request.id else { return false }
        defer { if opening?.id == request.id { opening = nil } }
        let capture = request.capture
        do {
            guard store.captures.contains(capture) else {
                throw CaptureError("The library changed. Review the captures and try again.")
            }
            let content = try await request.read(using: reader)
            guard !Task.isCancelled, opening?.id == request.id else { return false }
            // Files can replace the package after the reader opened its last file.
            try store.checkCurrent(capture)
            review = (capture, content)
            message = nil
            return true
        } catch {
            guard !Task.isCancelled, opening?.id == request.id else { return false }
            store.reload()
            message = error.localizedDescription
            throw error
        }
    }
}
