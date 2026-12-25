import CryptoKit
import Foundation

/// An error from reading, checking or writing a capture bundle.
public struct CaptureError: LocalizedError, Sendable, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// `manifest.json` of a companion capture bundle. Unknown fields are ignored
/// here and kept on disk, because an import copies the manifest bytes.
public struct CaptureManifest: Codable, Sendable, Equatable {
    public struct App: Codable, Sendable, Equatable {
        public var name, version, build: String
        public init(name: String, version: String, build: String) {
            self.name = name; self.version = version; self.build = build
        }
    }
    public struct Device: Codable, Sendable, Equatable {
        /// A model identifier such as `iPhone17,1`, never a marketing name.
        public var model, systemVersion: String
        public var capabilities: [String]
        public init(model: String, systemVersion: String, capabilities: [String]) {
            self.model = model; self.systemVersion = systemVersion; self.capabilities = capabilities
        }
    }
    public struct Clock: Codable, Sendable, Equatable {
        public var source, unit: String
        public init(source: String, unit: String) { self.source = source; self.unit = unit }
    }
    public struct File: Codable, Sendable, Equatable {
        public var path, role: String
        public var bytes: Int
        /// Lowercase hexadecimal SHA-256 of the file.
        public var sha256: String
        public init(path: String, role: String, bytes: Int, sha256: String) {
            self.path = path; self.role = role; self.bytes = bytes; self.sha256 = sha256
        }
    }

    public var format: String
    public var formatVersion: Int
    public var captureId: String
    /// RFC 3339, device clock, UTC.
    public var createdAt: String
    public var app: App
    public var device: Device
    public var clock: Clock
    public var files: [File]
    public var notes: String?
    public var studio: LightReferenceInfo

    public init(captureId: UUID, createdAt: Date, app: App, device: Device, clock: Clock,
                files: [File] = [], notes: String? = nil, studio: LightReferenceInfo) {
        format = CaptureBundle.format
        formatVersion = CaptureBundle.formatVersion
        self.captureId = captureId.uuidString
        self.createdAt = CaptureBundle.timestamp(createdAt)
        self.app = app; self.device = device; self.clock = clock
        self.files = files; self.notes = notes; self.studio = studio
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    public func files(role: String) -> [File] { files.filter { $0.role == role } }
    public func file(_ path: String) -> File? { files.first { $0.path == path } }
}

/// A `.lightreference` directory bundle: `manifest.json` and the payload files it names.
public struct CaptureBundle: Sendable {
    public static let format = "io.github.theisegoria.lightreference"
    public static let formatVersion = 1
    public static let fileExtension = "lightreference"
    public static let manifestName = "manifest.json"
    /// Studio Link's payload cap, shared by every companion bundle.
    public static let maximumBytes = 1 << 30
    static let maximumManifestBytes = 4 << 20

    public enum Role {
        public static let raw = "raw", hdr = "hdr", camera = "camera", geometry = "geometry", lights = "lights"
    }

    public let url: URL
    public let manifest: CaptureManifest
    /// Identity of the exact manifest bytes, including fields this version does not interpret.
    public let manifestSHA256: String
    public let manifestBytes: Int
    public var totalBytes: Int { manifest.files.reduce(0) { $0 + $1.bytes } }

    public static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: date)
    }

    public static func date(_ text: String) -> Date? {
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: text) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text)
    }

    public static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Hashes a file in 1 MiB pieces so a large bracket never has to fit in memory.
    public static func sha256(of file: URL) throws -> (bytes: Int, digest: String) {
        try stream(file, atMost: Int.max) { _ in }
    }

    private static func stream(_ file: URL, atMost limit: Int,
                               receive: (Data) -> Void) throws -> (bytes: Int, digest: String) {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256(), count = 0
        while count < limit {
            try Task.checkCancellation()
            guard let piece = try handle.read(upToCount: min(1 << 20, limit - count)), !piece.isEmpty else { break }
            hash.update(data: piece)
            count += piece.count
            receive(piece)
        }
        return (count, hash.finalize().map { String(format: "%02x", $0) }.joined())
    }

    /// A payload path is relative, uses `/`, and has no hidden, empty or parent components.
    public static func isSafe(path: String) -> Bool {
        guard (1...512).contains(path.utf8.count), !path.hasPrefix("/"), !path.contains("\\"),
              path.rangeOfCharacter(from: .controlCharacters) == nil,
              path.lowercased() != manifestName else { return false }
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && !$0.hasPrefix(".") && $0.utf8.count <= 255
        }
    }

    private static func checkDirectory(_ url: URL) throws {
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink == false else {
            throw CaptureError("Capture folders cannot be symbolic links.")
        }
    }

    /// A regular file at the end of a path can still be outside the package
    /// when the path includes an intermediate link. Check each parent too.
    private static func checkedFile(_ path: String, in bundle: URL) throws -> URL {
        try checkDirectory(bundle)
        var parent = bundle
        for part in path.split(separator: "/").dropLast() {
            parent.appendPathComponent(String(part), isDirectory: true)
            try checkDirectory(parent)
        }
        let target = bundle.appendingPathComponent(path)
        _ = try regularFileSize(target)
        return target
    }

    /// Checks the manifest for library listings without reading the RAW images.
    /// Always open the full bundle before using any payload.
    public static func readManifest(at url: URL) throws -> CaptureManifest {
        try readManifestSnapshot(at: url).manifest
    }

    /// Bind a library selection to the bytes read in the same bounded read as its metadata.
    public static func readManifestSnapshot(at url: URL) throws -> (manifest: CaptureManifest, sha256: String, bytes: Int) {
        let fm = FileManager.default
        var directory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &directory), directory.boolValue else {
            throw CaptureError("A capture bundle is a folder with a manifest.json.")
        }
        try Self.checkDirectory(url)
        let manifestURL = url.appendingPathComponent(Self.manifestName)
        guard let size = try? Self.regularFileSize(manifestURL), size <= Self.maximumManifestBytes else {
            throw CaptureError("The capture bundle has no readable manifest.json.")
        }
        let stream = try FileHandle(forReadingFrom: manifestURL)
        defer { try? stream.close() }
        guard let data = try stream.read(upToCount: maximumManifestBytes + 1), data.count == size else {
            throw CaptureError("The capture manifest changed while reading it.")
        }
        return try snapshot(data)
    }

    // A replacement must pass the same checks as a capture opened from Files.
    private static func snapshot(_ data: Data) throws -> (manifest: CaptureManifest, sha256: String, bytes: Int) {
        guard data.count <= maximumManifestBytes else {
            throw CaptureError("The capture description exceeds 4 MiB. Shorten the notes and save again.")
        }
        struct Head: Decodable { let format: String; let formatVersion: Int }
        guard let head = try? JSONDecoder().decode(Head.self, from: data) else {
            throw CaptureError("The capture manifest is not valid JSON with a format and version.")
        }
        guard head.format == Self.format else {
            throw CaptureError("This bundle has format \(head.format). Expected \(Self.format).")
        }
        guard head.formatVersion >= 1 else { throw CaptureError("The capture format version must be at least 1.") }
        guard head.formatVersion <= Self.formatVersion else {
            throw CaptureError("This capture uses format version \(head.formatVersion). This importer reads up to version \(Self.formatVersion).")
        }
        let manifest: CaptureManifest
        do { manifest = try JSONDecoder().decode(CaptureManifest.self, from: data) }
        catch { throw CaptureError("The capture manifest is incomplete: \(error.localizedDescription)") }
        guard UUID(uuidString: manifest.captureId) != nil else { throw CaptureError("The capture ID is not a UUID.") }
        guard Self.date(manifest.createdAt) != nil else { throw CaptureError("The capture time is not an RFC 3339 date.") }
        guard !manifest.files.isEmpty, manifest.files.count <= 4096 else {
            throw CaptureError("A capture lists between 1 and 4,096 files.")
        }
        var seen = Set<String>(), total = 0
        for file in manifest.files {
            guard Self.isSafe(path: file.path), seen.insert(file.path.lowercased()).inserted else {
                throw CaptureError("Unsafe or repeated path in the capture manifest: \(file.path)")
            }
            guard file.bytes >= 0, !file.role.isEmpty, file.sha256.utf8.count == 64,
                  file.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw CaptureError("Invalid size, role or hash for \(file.path).")
            }
            guard file.bytes <= Self.maximumBytes - total else { throw CaptureError("The capture is larger than 1 GiB.") }
            total += file.bytes
        }
        try manifest.studio.validate(manifest)
        return (manifest, sha256(data), data.count)
    }

    /// Reads and fully checks a bundle. Any failed check rejects the whole bundle.
    public init(url: URL) throws {
        try self.init(url: url, snapshot: Self.readManifestSnapshot(at: url))
    }

    private init(url: URL, snapshot: (manifest: CaptureManifest, sha256: String, bytes: Int)) throws {
        let (manifest, digest, bytes) = snapshot
        for file in manifest.files {
            _ = try Self.readVerified(file, in: url, keepBytes: false)
        }
        self.url = url
        self.manifest = manifest
        manifestSHA256 = digest
        manifestBytes = bytes
    }

    private init(moving verified: Self, to url: URL) {
        self.url = url
        manifest = verified.manifest
        manifestSHA256 = verified.manifestSHA256
        manifestBytes = verified.manifestBytes
    }

    private static func regularFileSize(_ url: URL) throws -> Int {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, let size = values.fileSize else {
            throw CaptureError("Not a regular file: \(url.lastPathComponent)")
        }
        return size
    }

    /// A file can be replaced after opening the capture. Only return the bytes
    /// hashed in this read against the original manifest.
    public func data(_ path: String) throws -> Data {
        guard let file = manifest.file(path) else { throw CaptureError("The capture has no file \(path).") }
        return try Self.readVerified(file, in: url, keepBytes: true)
    }

    private static func readVerified(_ file: CaptureManifest.File, in url: URL, keepBytes: Bool) throws -> Data {
        try Task.checkCancellation()
        guard let target = try? checkedFile(file.path, in: url),
              try regularFileSize(target) == file.bytes else {
            throw CaptureError("Missing file or wrong size: \(file.path)")
        }
        var data = Data(capacity: keepBytes ? file.bytes : 0)
        // Read at most one extra byte to detect growth after the size check.
        let result = try stream(target, atMost: file.bytes + 1) { piece in
            if keepBytes && piece.count <= file.bytes - data.count { data.append(piece) }
        }
        guard result.bytes == file.bytes, result.digest == file.sha256 else {
            throw CaptureError("Hash mismatch for \(file.path). The bundle was rejected.")
        }
        return data
    }

    /// Hashes the payload files already in `directory` and writes the manifest last.
    /// `entries` lists each payload path with its role, in manifest order.
    @discardableResult
    public static func seal(_ directory: URL, entries: [(path: String, role: String)],
                            manifest template: CaptureManifest) throws -> CaptureBundle {
        var manifest = template
        var remaining = maximumBytes
        manifest.files = try entries.map { entry in
            guard isSafe(path: entry.path) else { throw CaptureError("Unsafe capture path: \(entry.path)") }
            let target = try checkedFile(entry.path, in: directory)
            let size = try regularFileSize(target)
            guard size <= remaining else { throw CaptureError("The capture is larger than 1 GiB.") }
            let (bytes, digest) = try stream(target, atMost: size + 1) { _ in }
            guard bytes == size else { throw CaptureError("The capture changed while saving \(entry.path).") }
            remaining -= bytes
            return CaptureManifest.File(path: entry.path, role: entry.role, bytes: bytes, sha256: digest)
        }
        // Validate the exact encoded bytes and recheck each payload before the
        // atomic replacement. A failed reseal must leave the old index intact.
        let data = try manifest.encoded()
        let verified = try CaptureBundle(url: directory, snapshot: snapshot(data))
        try Task.checkCancellation()
        try data.write(to: directory.appendingPathComponent(manifestName), options: .atomic)
        return verified
    }

    /// Writes a small bundle from memory into a new folder.
    @discardableResult
    public static func write(to directory: URL, files: [(path: String, role: String, data: Data)],
                             manifest: CaptureManifest) throws -> CaptureBundle {
        try publish(to: directory) { stage in
            for file in files {
                try Task.checkCancellation()
                guard isSafe(path: file.path) else { throw CaptureError("Unsafe capture path: \(file.path)") }
                let target = stage.appendingPathComponent(file.path)
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try file.data.write(to: target)
            }
            return try seal(stage, entries: files.map { ($0.path, $0.role) }, manifest: manifest)
        }
    }

    /// Copies the manifest and the files it lists into a new folder, then checks the copy.
    /// The copy is staged beside the destination, so a failure leaves nothing behind.
    @discardableResult
    public func copy(to destination: URL) throws -> CaptureBundle {
        try Self.publish(to: destination) { stage in
            let fm = FileManager.default
            let listed = [(Self.manifestName, manifestBytes)] + manifest.files.map { ($0.path, $0.bytes) }
            for (path, bytes) in listed {
                try Task.checkCancellation()
                let target = stage.appendingPathComponent(path)
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                let source = try Self.checkedFile(path, in: url)
                guard try Self.regularFileSize(source) == bytes else {
                    throw CaptureError("The selected capture changed. Select it again.")
                }
                try fm.copyItem(at: source, to: target)
            }
            let verified = try CaptureBundle(url: stage)
            guard verified.manifestSHA256 == manifestSHA256 else {
                throw CaptureError("The selected capture changed. Select it again.")
            }
            return verified
        }
    }

    private static func publish(to destination: URL, populate: (URL) throws -> CaptureBundle) throws -> CaptureBundle {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: destination.path) else {
            throw CaptureError("A capture named \(destination.lastPathComponent) is already there.")
        }
        let parent = destination.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let stage = parent.appendingPathComponent("capture-import-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        do {
            let verified = try populate(stage)
            try Task.checkCancellation()
            try fm.moveItem(at: stage, to: destination)
            return CaptureBundle(moving: verified, to: destination)
        } catch {
            try? fm.removeItem(at: stage)
            throw error
        }
    }
}
