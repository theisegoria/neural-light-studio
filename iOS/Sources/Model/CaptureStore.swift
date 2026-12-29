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

    /// Confirm the payloads and the exact contents of every parent folder,
    /// including hidden files. A personal note can live beside a RAW shot.
    private func checkForRemoval() throws {
        let bundle = try CaptureBundle(url: checkedURL())
        guard bundle.manifestSHA256 == manifestSHA256 else {
            throw CaptureError("This capture changed. Select it again.")
        }
        var children: [String: Set<String>] = ["": [CaptureBundle.manifestName]]
        for file in manifest.files {
            var parent = ""
            for component in file.path.split(separator: "/") {
                children[parent, default: []].insert(String(component))
                parent = parent.isEmpty ? String(component) : parent + "/" + component
            }
        }
        for (path, expected) in children {
            let folder = path.isEmpty ? url : url.appendingPathComponent(path)
            let found = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            guard Set(found) == expected else {
                throw CaptureError("This capture contains extra files. Move them out in Files before deleting it.")
            }
        }
    }

    @concurrent static func removeReviewed(_ selected: [StoredCapture]) async throws {
        // A known problem with the last selection must preserve the first.
        if selected.count > 1 {
            for capture in selected { try capture.checkForRemoval() }
        }
        for capture in selected {
            try Task.checkCancellation()
            var failure: NSError?
            var result: Result<Void, Error>?
            NSFileCoordinator().coordinate(writingItemAt: capture.url, options: .forDeleting, error: &failure) { url in
                result = Result {
                    guard url.resolvingSymlinksInPath().path == capture.url.resolvingSymlinksInPath().path else {
                        throw CaptureError("The capture moved. Review the Library again.")
                    }
                    try capture.checkForRemoval()
                    try FileManager.default.removeItem(at: capture.url)
                }
            }
            if let failure { throw failure }
            guard let result else { throw CaptureError("The capture could not be removed.") }
            try result.get()
        }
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
    /// Captures in progress, outside the folder that Files shows. A library of its own has its drafts beside it.
    let drafts: URL
    private(set) var deleting = false
    private(set) var captures: [StoredCapture] = []

    init(root: URL? = nil) {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.root = root ?? documents.appendingPathComponent("Captures", isDirectory: true)
        drafts = root.map { $0.deletingLastPathComponent().appendingPathComponent($0.lastPathComponent + "-Drafts", isDirectory: true) }
            ?? URL.applicationSupportDirectory.appendingPathComponent("Drafts", isDirectory: true)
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
    func adopt(_ staged: CaptureBundle, name: String, didPublish: (URL) -> Void = { _ in }) throws -> StoredCapture {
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
        // The move commits the save. Files can rename the capture before
        // reload finishes, but the caller no longer owns the draft path.
        didPublish(target)
        reload()
        guard let stored = captures.first(where: {
            $0.url.lastPathComponent == target.lastPathComponent && $0.manifestSHA256 == staged.manifestSHA256
        }) else {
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

    func delete(_ capture: StoredCapture) async throws {
        guard !deleting else { throw CaptureError("Wait for the current deletion to finish.") }
        deleting = true
        defer { deleting = false; reload() }
        try checkCurrent(capture)
        try await StoredCapture.removeReviewed([capture])
    }

    func deleteAll(confirmed: [StoredCapture]) async throws {
        guard !deleting else { throw CaptureError("Wait for the current deletion to finish.") }
        deleting = true
        defer { deleting = false; reload() }
        reload()
        guard confirmed == captures else {
            throw CaptureError("The library changed. Review the captures and try again.")
        }
        try await StoredCapture.removeReviewed(confirmed)
    }

    nonisolated static func protect(_ folder: URL) {
        let fm = FileManager.default
        let attributes: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.complete]
        try? fm.setAttributes(attributes, ofItemAtPath: folder.path)
        guard let walker = fm.enumerator(at: folder, includingPropertiesForKeys: nil) else { return }
        for case let item as URL in walker { try? fm.setAttributes(attributes, ofItemAtPath: item.path) }
    }
}
