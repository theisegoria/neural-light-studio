import CompanionFormat
import Foundation
import Observation

struct StoredCapture: Identifiable, Equatable, Sendable {
    let url: URL
    let manifest: CaptureManifest
    let manifestSHA256: String
    let id: String
    let bytes: Int
    let shots: Int
    let created: Date

    init(at url: URL) throws {
        // Files can copy a package without changing its capture UUID. A later
        // replacement can also reuse the same name, even with the same manifest.
        let url = URL(fileURLWithPath: url.path, isDirectory: true)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              let number = attributes[.systemFileNumber] as? NSNumber else {
            throw CaptureError("This capture is no longer a folder.")
        }
        let snapshot = try CaptureBundle.readManifestSnapshot(at: url)
        let manifest = snapshot.manifest
        self.url = url
        self.manifest = manifest
        manifestSHA256 = snapshot.sha256
        id = "\(manifest.captureId)-\(number)-\(url.lastPathComponent)"
        bytes = manifest.files.reduce(0) { $0 + $1.bytes }
        shots = LightReferenceInfo.shots(manifest).count
        created = CaptureBundle.date(manifest.createdAt) ?? .distantPast
    }

    /// Share and transfer requests may run well after the row was selected.
    func checkedURL() throws -> URL {
        let parent = try FileManager.default.attributesOfItem(atPath: url.deletingLastPathComponent().path)
        guard parent[.type] as? FileAttributeType == .typeDirectory, try StoredCapture(at: url) == self else {
            throw CaptureError("The capture changed. Select it again in the Library.")
        }
        return url
    }

    /// Never give the share sheet the mutable Files directory or its private, unlisted files.
    @concurrent func prepareShare(in temporary: URL = FileManager.default.temporaryDirectory) async throws -> PreparedCaptureShare {
        try Task.checkCancellation()
        let checked = try CaptureBundle(url: checkedURL())
        guard checked.manifestSHA256 == manifestSHA256 else {
            throw CaptureError("The capture changed. Select it again in the Library.")
        }
        let directory = temporary.appendingPathComponent("share-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let share = PreparedCaptureShare(directory: directory, name: url.lastPathComponent)
        try checked.copy(to: share.url)
        CaptureStore.protect(directory)
        try Task.checkCancellation()
        return share
    }
}

/// The share sheet and the system activity retain this copy until they finish or cancel.
final class PreparedCaptureShare: Identifiable, Sendable {
    private let directory: URL
    let url: URL

    fileprivate init(directory: URL, name: String) {
        self.directory = directory
        url = directory.appendingPathComponent(name, isDirectory: true)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}

/// Captures on this phone: `Documents/Captures`, protected until the phone is unlocked.
@MainActor @Observable final class CaptureStore {
    let root: URL
    private(set) var captures: [StoredCapture] = []

    init(root: URL? = nil) {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.root = root ?? documents.appendingPathComponent("Captures", isDirectory: true)
        reload()
    }

    var storageBytes: Int { captures.reduce(0) { $0 + $1.bytes } }

    func reload() {
        let fm = FileManager.default
        guard isLibraryFolder else { captures = []; return }
        let folders = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        captures = folders.filter { $0.pathExtension == CaptureBundle.fileExtension }.compactMap { url in
            try? StoredCapture(at: url)
        }.sorted { $0.created == $1.created ? $0.id < $1.id : $0.created > $1.created }
    }

    private var isLibraryFolder: Bool {
        let attributes = try? FileManager.default.attributesOfItem(atPath: root.path)
        return attributes?[.type] as? FileAttributeType == .typeDirectory
    }

    /// Moves a sealed bundle into the library and applies complete file protection.
    @discardableResult
    func adopt(_ staged: CaptureBundle, name: String) throws -> StoredCapture {
        let fm = FileManager.default
        guard !name.contains("/"), CaptureBundle.isSafe(path: name) else {
            throw CaptureError("Choose a file name inside the capture library.")
        }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        guard isLibraryFolder else { throw CaptureError("Cannot open the capture library.") }
        var target = root.appendingPathComponent(name + "." + CaptureBundle.fileExtension, isDirectory: true)
        var suffix = 2
        while fm.fileExists(atPath: target.path) {
            target = root.appendingPathComponent("\(name)-\(suffix)." + CaptureBundle.fileExtension, isDirectory: true)
            suffix += 1
        }
        // Both seal and copy have already verified every payload. Protect
        // only the new capture, not every RAW file on the phone on each save.
        try? fm.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: root.path)
        Self.protect(staged.url)
        try fm.moveItem(at: staged.url, to: target)
        reload()
        guard let stored = captures.first(where: { $0.url.lastPathComponent == target.lastPathComponent }) else {
            throw CaptureError("The capture was saved but could not be listed. Check Files.")
        }
        return stored
    }

    /// Copies a bundle in, for the replay fixture. Returns nil if that capture is already there.
    @discardableResult
    func importCopy(of bundle: CaptureBundle, name: String) throws -> StoredCapture? {
        guard !captures.contains(where: { $0.manifest.captureId == bundle.manifest.captureId }) else { return nil }
        let stage = FileManager.default.temporaryDirectory.appendingPathComponent("import-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: stage) }
        return try adopt(bundle.copy(to: stage), name: name)
    }

    func checkCurrent(_ capture: StoredCapture) throws {
        guard isLibraryFolder, captures.contains(capture), (try? capture.checkedURL()) != nil else {
            throw CaptureError("The library changed. Review the captures and try again.")
        }
    }

    func delete(_ capture: StoredCapture) throws {
        defer { reload() }
        try checkCurrent(capture)
        try FileManager.default.removeItem(at: capture.url)
    }

    func deleteAll(confirmed: [StoredCapture]) throws {
        defer { reload() }
        reload()
        guard confirmed == captures else {
            throw CaptureError("The library changed. Review the captures and try again.")
        }
        for capture in confirmed { try FileManager.default.removeItem(at: capture.url) }
    }

    nonisolated static func protect(_ folder: URL) {
        let fm = FileManager.default
        let attributes: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.complete]
        try? fm.setAttributes(attributes, ofItemAtPath: folder.path)
        guard let walker = fm.enumerator(at: folder, includingPropertiesForKeys: nil) else { return }
        for case let item as URL in walker { try? fm.setAttributes(attributes, ofItemAtPath: item.path) }
    }
}
