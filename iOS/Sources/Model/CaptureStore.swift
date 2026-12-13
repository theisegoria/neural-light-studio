import CompanionFormat
import Foundation
import Observation

struct StoredCapture: Identifiable, Equatable {
    let url: URL
    let manifest: CaptureManifest
    var id: String { manifest.captureId }
    var bytes: Int { manifest.files.reduce(0) { $0 + $1.bytes } }
    var shots: Int { LightReferenceInfo.shots(manifest).count }
    var created: Date { CaptureBundle.date(manifest.createdAt) ?? .distantPast }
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
        let folders = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        captures = folders.filter { $0.pathExtension == CaptureBundle.fileExtension }.compactMap { url in
            guard let data = try? Data(contentsOf: url.appendingPathComponent(CaptureBundle.manifestName)),
                  let manifest = try? JSONDecoder().decode(CaptureManifest.self, from: data),
                  manifest.format == CaptureBundle.format else { return nil }
            return StoredCapture(url: url, manifest: manifest)
        }.sorted { $0.created > $1.created }
    }

    /// Moves a sealed bundle into the library and applies complete file protection.
    @discardableResult
    func adopt(_ staged: URL, name: String) throws -> StoredCapture {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        var target = root.appendingPathComponent(name + "." + CaptureBundle.fileExtension, isDirectory: true)
        var suffix = 2
        while fm.fileExists(atPath: target.path) {
            target = root.appendingPathComponent("\(name)-\(suffix)." + CaptureBundle.fileExtension, isDirectory: true)
            suffix += 1
        }
        let bundle = try CaptureBundle(url: staged)
        try fm.moveItem(at: staged, to: target)
        Self.protect(root)
        reload()
        return StoredCapture(url: target, manifest: bundle.manifest)
    }

    /// Copies a bundle in, for the replay fixture. Returns nil if that capture is already there.
    @discardableResult
    func importCopy(of bundle: CaptureBundle, name: String) throws -> StoredCapture? {
        guard !captures.contains(where: { $0.id == bundle.manifest.captureId }) else { return nil }
        let stage = FileManager.default.temporaryDirectory.appendingPathComponent("import-" + UUID().uuidString, isDirectory: true)
        try bundle.copy(to: stage)
        return try adopt(stage, name: name)
    }

    func delete(_ capture: StoredCapture) {
        try? FileManager.default.removeItem(at: capture.url)
        reload()
    }

    func deleteAll() {
        for capture in captures { try? FileManager.default.removeItem(at: capture.url) }
        reload()
    }

    static func protect(_ folder: URL) {
        let fm = FileManager.default
        let attributes: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.complete]
        try? fm.setAttributes(attributes, ofItemAtPath: folder.path)
        guard let walker = fm.enumerator(at: folder, includingPropertiesForKeys: nil) else { return }
        for case let item as URL in walker { try? fm.setAttributes(attributes, ofItemAtPath: item.path) }
    }
}
