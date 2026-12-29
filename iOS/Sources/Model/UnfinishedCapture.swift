import CompanionFormat
import Foundation

/// A capture in progress on disk. `<id>/` holds the shots and the room, and `<id>.json` beside it lists them. The list is
/// replaced in one step after every change, so whatever ends the app, every finished shot is still there. The folder
/// becomes the saved capture, so nothing private to the draft may be inside it.
struct DraftFolder: Equatable, Sendable {
    struct Shot: Codable, Equatable, Sendable {
        struct File: Codable, Equatable, Sendable { let path, role: String }
        let id: String
        let lampsOn: [String]
        let linear: Bool
        let files: [File]
        let bytes: Int
    }

    struct Pending: Codable, Equatable, Sendable {
        let id: String
        let lampsOn: [String]
        let linear: Bool
    }

    struct List: Codable, Equatable, Sendable {
        static let currentVersion = 1
        var version = currentVersion
        var changed = Date()
        var shots: [Shot] = []
        /// The shot being written. If the app ends, or the disk fills up, before it is listed, this is enough to find it.
        var pending: Pending?
        /// Shots that couldn't be read back. Their files stay where they are.
        var unreadable: [String] = []
        var lamps: [LampEntry] = []
        var surfaceColors: [String: SIMD3<Float>] = [:]
        var grayCard: LightReferenceInfo.GrayCard?
        var notes = ""
    }

    let files: URL
    var list: URL { files.appendingPathExtension("json") }
    var room: URL { files.appendingPathComponent(LightReferenceInfo.roomPath) }

    /// Starts an empty draft. The list comes first, so there is never a folder without one.
    static func create(in root: URL) throws -> DraftFolder {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        // Up to 1 GiB for a short time. Only saved captures belong in a backup.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var excluded = root
        try? excluded.setResourceValues(values)
        // As the library: unreadable while the phone is locked. New files take this over from the folder.
        CaptureStore.protect(root)
        let folder = DraftFolder(files: root.appendingPathComponent(UUID().uuidString, isDirectory: true))
        try folder.write(List())
        try fm.createDirectory(at: folder.files, withIntermediateDirectories: false)
        return folder
    }

    func write(_ contents: List) throws {
        try JSONEncoder().encode(contents).write(to: list, options: .atomic)
    }

    /// The camera file is the last one of a shot, so with it the shot is complete.
    func isComplete(_ shot: String) -> Bool {
        FileManager.default.fileExists(atPath: files.appendingPathComponent(LightReferenceInfo.cameraPath(shot)).path)
    }

    /// A shot that was finished but not listed any more, as `ShotPipeline` wrote it.
    func shot(_ pending: Pending) throws -> Shot {
        let folder = files.appendingPathComponent(LightReferenceInfo.cameraPath(pending.id)).deletingLastPathComponent()
        let start = folder.path.dropFirst(files.path.count + 1)
        var bytes = 0
        let found = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            .map { file in
                bytes += try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                let path = start + "/" + file.lastPathComponent
                let role = path == LightReferenceInfo.radiancePath(pending.id) ? CaptureBundle.Role.hdr
                    : path == LightReferenceInfo.cameraPath(pending.id) ? CaptureBundle.Role.camera : CaptureBundle.Role.raw
                return Shot.File(path: String(path), role: role)
            }
        return Shot(id: pending.id, lampsOn: pending.lampsOn, linear: pending.linear, files: found, bytes: bytes)
    }

    func writeRoom(_ surfaces: [RoomSurface]) throws {
        if !surfaces.isEmpty { try RoomGLTF.room(surfaces).write(to: room, options: .atomic) }
        else if FileManager.default.fileExists(atPath: room.path) { try FileManager.default.removeItem(at: room) }
    }

    /// The list goes last. Without its folder it means that the capture was saved or deleted.
    func delete() throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: files.path) { try fm.removeItem(at: files) }
        try? fm.removeItem(at: list)
    }
}

/// A capture that was neither saved nor discarded when the app ended last time.
struct UnfinishedCapture: Identifiable, Equatable, Sendable {
    let folder: DraftFolder
    /// Nil when the list is damaged or comes from a newer version. Its files stay until the person deletes them.
    let list: DraftFolder.List?
    let hasRoom: Bool
    let changed: Date
    var id: URL { folder.files }
    var canSave: Bool { list?.shots.isEmpty == false }

    var summary: String {
        let when = changed.formatted(date: .abbreviated, time: .shortened)
        guard let list else { return "A capture from \(when) wasn't saved. This version of the app can't read its list." }
        return switch list.shots.count {
        case 0: hasRoom ? "A room scan from \(when) wasn't saved." : "A shot from \(when) wasn't finished."
        case 1: "One shot from \(when) wasn't saved to the library."
        default: "\(list.shots.count) shots from \(when) weren't saved to the library."
        }
    }

    /// The newest one that can be read, or else the newest one. Another waits for the next start.
    static func find(in root: URL) -> UnfinishedCapture? {
        let fm = FileManager.default
        let lists = ((try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.pathExtension == "json" }
        let found = lists.compactMap { url -> UnfinishedCapture? in
            let folder = DraftFolder(files: url.deletingPathExtension())
            guard fm.fileExists(atPath: folder.files.path) else { try? fm.removeItem(at: url); return nil }
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            let hasRoom = fm.fileExists(atPath: folder.room.path)
            guard let data = try? Data(contentsOf: url), let list = try? JSONDecoder().decode(DraftFolder.List.self, from: data),
                  list.version == DraftFolder.List.currentVersion else {
                return UnfinishedCapture(folder: folder, list: nil, hasRoom: hasRoom, changed: modified)
            }
            // Nothing was ever written here. A folder that can't be read now is not empty.
            if (try? fm.subpathsOfDirectory(atPath: folder.files.path))?.allSatisfy({ $0 == "shots" }) == true {
                try? folder.delete()
                return nil
            }
            return UnfinishedCapture(folder: folder, list: list, hasRoom: hasRoom, changed: list.changed)
        }
        return found.max { ($0.list != nil ? 1 : 0, $0.changed) < ($1.list != nil ? 1 : 0, $1.changed) }
    }

    struct Loaded: Sendable {
        var list: DraftFolder.List
        var shots: [ShotSummary] = []
        var room: [RoomSurface] = []
        /// What couldn't be read this time, in words.
        var unreadable: [String] = []
        /// The shot that the end of the app cut off. What there was of it is gone.
        var unfinished: [String] = []
    }

    /// Reads every shot back, also one that was finished but not listed any more.
    @concurrent func load() async throws -> Loaded {
        guard var list else { throw CaptureError("This version of the app can't read the unfinished capture.") }
        let fm = FileManager.default
        var loaded = Loaded(list: list)
        if let pending = list.pending, folder.isComplete(pending.id), !list.shots.contains(where: { $0.id == pending.id }) {
            list.shots.append(try folder.shot(pending))
        }
        list.pending = nil
        for shot in list.shots {
            do {
                var bytes = 0
                for file in shot.files {
                    let values = try folder.files.appendingPathComponent(file.path).resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                    guard values.isRegularFile == true else { throw CaptureError("\(file.path) is missing.") }
                    bytes += values.fileSize ?? 0
                }
                guard bytes == shot.bytes else { throw CaptureError("Shot \(shot.id) is incomplete.") }
                let radiance = try Data(contentsOf: folder.files.appendingPathComponent(LightReferenceInfo.radiancePath(shot.id)))
                let camera = try Data(contentsOf: folder.files.appendingPathComponent(LightReferenceInfo.cameraPath(shot.id)))
                loaded.shots.append(ShotSummary(id: shot.id, radiance: try RadianceImage(radiance), camera: try ShotCamera(camera),
                                                lampsOn: shot.lampsOn, linear: shot.linear))
            } catch {
                loaded.unreadable.append("shot \(shot.id)")
                list.unreadable.append(shot.id)
            }
        }
        if hasRoom {
            do {
                loaded.room = try RoomGLTF.readRoom(Data(contentsOf: folder.room))
                for i in loaded.room.indices { loaded.room[i].baseColor = list.surfaceColors[loaded.room[i].name] ?? loaded.room[i].baseColor }
            } catch {
                // Saving or a new scan would replace it under its own name.
                try? fm.moveItem(at: folder.room, to: folder.room.appendingPathExtension("unreadable"))
                loaded.unreadable.append("the room scan")
            }
        }
        let listed = Set(list.shots.map(\.id) + list.unreadable), shots = folder.files.appendingPathComponent("shots", isDirectory: true)
        for name in (try? fm.contentsOfDirectory(atPath: shots.path)) ?? [] where !listed.contains(name) {
            if folder.isComplete(name) {
                loaded.unreadable.append("shot \(name)")
                list.unreadable.append(name)
            } else {
                try fm.removeItem(at: shots.appendingPathComponent(name))
                loaded.unfinished.append(name)
            }
        }
        let readable = Set(loaded.shots.map(\.id))
        list.shots.removeAll { !readable.contains($0.id) }
        if let card = list.grayCard, !readable.contains(card.shot) { list.grayCard = nil }
        loaded.list = list
        return loaded
    }
}
