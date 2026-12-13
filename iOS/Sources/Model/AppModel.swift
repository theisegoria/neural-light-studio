import CompanionFormat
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

struct ShotSummary: Identifiable, Equatable {
    let id: String
    var radiance: RadianceImage
    var camera: ShotCamera
    var lampsOn: [String]
    var linear: Bool
}

/// What the Review screen shows: the capture in progress or one from the library.
struct CaptureContent: Equatable {
    var title: String
    var shots: [ShotSummary] = []
    var room: [RoomSurface] = []
    var lamps: [Lamp] = []
    var grayCard: LightReferenceInfo.GrayCard?

    init(title: String) { self.title = title }

    init(bundle: CaptureBundle, title: String) throws {
        self.title = title
        let manifest = bundle.manifest
        for shot in LightReferenceInfo.shots(manifest) {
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

struct CaptureSettings: Equatable {
    var bracketCount = 3
    var stepEV = 2.0
    var mergedWidth = 1024

    static func load(_ defaults: UserDefaults = .standard) -> CaptureSettings {
        var settings = CaptureSettings()
        if defaults.object(forKey: "bracketCount") != nil { settings.bracketCount = defaults.integer(forKey: "bracketCount") }
        if defaults.object(forKey: "stepEV") != nil { settings.stepEV = defaults.double(forKey: "stepEV") }
        if defaults.object(forKey: "mergedWidth") != nil { settings.mergedWidth = defaults.integer(forKey: "mergedWidth") }
        return settings
    }

    func save(_ defaults: UserDefaults = .standard) {
        defaults.set(bracketCount, forKey: "bracketCount")
        defaults.set(stepEV, forKey: "stepEV")
        defaults.set(mergedWidth, forKey: "mergedWidth")
    }
}

@MainActor @Observable final class AppModel {
    let source: any CaptureSource
    let store: CaptureStore
    var settings: CaptureSettings { didSet { settings.save() } }
    var firstRunDone: Bool { didSet { UserDefaults.standard.set(firstRunDone, forKey: "firstRunDone") } }

    var lamps: [LampEntry] = []
    /// The capture being made. Its files are in `draftFolder` until it is saved.
    var draft = CaptureContent(title: "New capture")
    var surfaceColors: [String: SIMD3<Float>] = [:]
    var notes = ""
    /// A library capture opened for review, or nil to review the draft.
    var opened: CaptureContent?
    var busy = false
    var message: String?
    private var draftFolder: URL?
    private var entries: [(path: String, role: String)] = []
    private var anyNonLinear = false

    init(source: any CaptureSource, store: CaptureStore = CaptureStore()) {
        self.source = source
        self.store = store
        settings = CaptureSettings.load()
        firstRunDone = UserDefaults.standard.bool(forKey: "firstRunDone")
    }

    /// The live source on a phone with a camera, the replay source otherwise or when asked.
    static func launch(arguments: [String] = ProcessInfo.processInfo.arguments) -> AppModel {
        if arguments.contains("-resetState") {
            for key in ["firstRunDone", "bracketCount", "stepEV", "mergedWidth"] { UserDefaults.standard.removeObject(forKey: key) }
        }
        let store: CaptureStore
        if arguments.contains("-resetState") {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ui-captures", isDirectory: true)
            try? FileManager.default.removeItem(at: root)
            store = CaptureStore(root: root)
        } else { store = CaptureStore() }
        let wantsReplay = arguments.contains("-replay") || !LiveSource.isAvailable
        if !wantsReplay { return AppModel(source: LiveSource(), store: store) }
        if let url = ReplaySource.fixtureURL(), let bundle = try? CaptureBundle(url: url),
           let replay = try? ReplaySource(bundle: bundle) {
            let model = AppModel(source: replay, store: store)
            model.lamps = replay.recordedLamps().map { LampEntry(name: $0.name, position: $0.position, color: $0.color) }
            _ = try? store.importCopy(of: bundle, name: "Sample")
            return model
        }
        let model = AppModel(source: LiveSource(), store: store)
        model.message = "The replay fixture is missing from this build."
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
            let input = try await source.shoot(plan)
            let name = LightReferenceInfo.shotName(draft.shots.count + 1)
            let directory = try folder()
            let output = try await Task.detached(priority: .userInitiated) {
                try ShotPipeline.assemble(input, shot: name, into: directory)
            }.value
            entries += output.entries
            anyNonLinear = anyNonLinear || !output.linear
            draft.shots.append(ShotSummary(id: name, radiance: output.radiance, camera: output.camera,
                                           lampsOn: lamps.filter(\.isOn).map(\.name), linear: output.linear))
            opened = nil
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
            let colors = surfaceColors
            let result = try await Task.detached(priority: .userInitiated) {
                try RoomScan.merge(anchors, colors: colors)
            }.value
            draft.room = result.surfaces
            opened = nil
            message = "Room: \(result.triangles) triangles from \(result.sourceTriangles), cells of \(String(format: "%.0f", result.cellSize * 100)) cm."
        } catch { message = error.localizedDescription }
    }

    func setBaseColor(_ color: SIMD3<Float>, for surface: String) {
        surfaceColors[surface] = color
        for i in draft.room.indices where draft.room[i].name == surface { draft.room[i].baseColor = color }
    }

    func setGrayCard(shot: String, rgb: SIMD3<Float>) {
        draft.grayCard = .init(shot: shot, rgb: [rgb.x, rgb.y, rgb.z])
    }

    var placedLamps: [Lamp] {
        lamps.compactMap { lamp in lamp.position.map { Lamp(name: lamp.name, position: $0, color: lamp.color) } }
    }

    /// Seals the draft into a bundle and moves it into the library.
    func saveCapture(now: Date = Date()) {
        guard !draft.shots.isEmpty else { message = "Take at least one shot first."; return }
        do {
            let directory = try folder()
            var all = entries
            if !draft.room.isEmpty {
                try RoomGLTF.room(draft.room).write(to: directory.appendingPathComponent(LightReferenceInfo.roomPath))
                all.append((LightReferenceInfo.roomPath, CaptureBundle.Role.geometry))
            }
            if !placedLamps.isEmpty {
                try RoomGLTF.lights(placedLamps).write(to: directory.appendingPathComponent(LightReferenceInfo.lightsPath))
                all.append((LightReferenceInfo.lightsPath, CaptureBundle.Role.lights))
            }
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
            try CaptureBundle.seal(directory, entries: all, manifest: manifest)
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyyMMdd-HHmmss"
            let stored = try store.adopt(directory, name: "Room-" + formatter.string(from: now))
            discardDraft()
            message = "Saved \(stored.url.lastPathComponent)."
        } catch { message = error.localizedDescription }
    }

    func discardDraft() {
        if let draftFolder { try? FileManager.default.removeItem(at: draftFolder) }
        draftFolder = nil
        entries = []
        anyNonLinear = false
        draft = CaptureContent(title: "New capture")
    }

    func open(_ capture: StoredCapture) {
        do { opened = try CaptureContent(bundle: CaptureBundle(url: capture.url), title: capture.url.deletingPathExtension().lastPathComponent) }
        catch { message = error.localizedDescription }
    }
}
