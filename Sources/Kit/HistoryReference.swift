import Foundation
import CryptoKit
import Darwin

/// A content pin relative to the directory containing a project file.
/// Folder pins cover precisely the bytes of their manifest.json.
public struct HistoryReference: Codable, Sendable, Equatable {
    public let kind, role, path, sha256: String

    private enum CodingKeys: String, CodingKey { case kind, role, path, sha256 }
    private enum AccessError: Error { case missing, unsafe }

    public static func make(file: URL, relativeTo project: URL, kind: String, role: String) throws -> Self {
        let root = try projectDirectory(project)
        let asset = try components(file)
        guard asset.count > root.count, asset.starts(with:root) else {
            throw HistoryError("Select a local asset inside the project folder.")
        }
        let path = asset.dropFirst(root.count).joined(separator:"/")
        try validateFields(kind:kind,role:role,path:path)
        do {
            let digest = try fingerprint(path,project:project)
            return Self(kind:kind,role:role,path:path,sha256:digest)
        } catch AccessError.missing {
            throw HistoryError("The referenced file or folder manifest is missing.")
        } catch {
            throw HistoryError("Choose a local regular file or a folder with a safe manifest.json.")
        }
    }

    /// Refreshing is explicit. Merely checking a reference never accepts new bytes.
    public func relink(file: URL, relativeTo project: URL) throws -> Self {
        try validate()
        return try Self.make(file:file,relativeTo:project,kind:kind,role:role)
    }

    public func validate() throws {
        try Self.validateFields(kind:kind,role:role,path:path)
        guard sha256.utf8.count == 64,
              sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw HistoryError("A reference needs a lowercase SHA-256 digest.")
        }
    }

    public func status(relativeTo project: URL) -> String {
        do {
            try validate()
            return try Self.fingerprint(path,project:project) == sha256 ? "current" : "changed"
        } catch AccessError.missing { return "missing" }
        catch { return "unsafe" }
    }

    private static func validateFields(kind: String, role: String, path: String) throws {
        func identifier(_ text: String) -> Bool {
            func alphanumeric(_ c: UInt8) -> Bool {
                (48...57).contains(c) || (65...90).contains(c) || (97...122).contains(c)
            }
            guard (1...64).contains(text.utf8.count), let first = text.utf8.first, alphanumeric(first),
                  let last = text.utf8.last, alphanumeric(last), !text.contains("..") else { return false }
            return text.utf8.allSatisfy { alphanumeric($0) || $0 == 45 || $0 == 46 || $0 == 95 }
        }
        guard identifier(kind), identifier(role) else {
            throw HistoryError("Use short alphanumeric reference identifiers with dots, underscores or hyphens.")
        }
        guard (1...1023).contains(path.utf8.count), !path.contains(where:{ "\\:%~".contains($0) }),
              path.rangeOfCharacter(from:.controlCharacters) == nil else {
            throw HistoryError("Invalid relative reference path.")
        }
        for part in path.split(separator:"/",omittingEmptySubsequences:false) {
            let name = part.lowercased()
            guard !part.isEmpty, part.utf8.count <= 255, !part.hasPrefix("."),
                  !part.hasPrefix(" "), !part.hasSuffix(" "), !part.hasSuffix("."),
                  !["credentials","credentials.json","secrets.json","token.json","id_rsa","id_dsa",
                    "id_ecdsa","id_ed25519","authorized_keys"].contains(name),
                  ![".key",".pem",".p12",".pfx",".keychain",".keychain-db",".mobileprovision"].contains(where:name.hasSuffix)
            else { throw HistoryError("References cannot use hidden, credential or non-local paths.") }
        }
    }

    // Compare lexical components before filesystem access. Never resolve an
    // untrusted symlink to derive a path for storage.
    private static func components(_ url: URL) throws -> [String] {
        let raw = url.path(percentEncoded:false)
        guard url.isFileURL, url.baseURL == nil, (url.host ?? "").isEmpty,
              url.query == nil, url.fragment == nil, url.user == nil, url.password == nil,
              raw.hasPrefix("/"), !raw.utf8.contains(0), !raw.contains("//"),
              !url.path(percentEncoded:true).lowercased().contains("%2f") else {
            throw HistoryError("Select an absolute local file URL.")
        }
        var parts = raw.split(separator:"/").map(String.init)
        guard !parts.isEmpty, !parts.contains("."), !parts.contains("..") else {
            throw HistoryError("Relative traversal is not allowed.")
        }
        // macOS spells its temporary directories both ways. These system
        // aliases are normalized lexically without following user-owned links.
        if parts[0] == "var" || parts[0] == "tmp" { parts.insert("private",at:0) }
        return parts
    }

    private static func projectDirectory(_ project: URL) throws -> [String] {
        let components = try components(project)
        guard components.count > 1, !project.hasDirectoryPath else {
            throw HistoryError("Choose a project file inside a local folder.")
        }
        return Array(components.dropLast())
    }

    /// Check cached mount metadata before opening a path. Reject non-local
    /// volumes and automount triggers, then verify the opened descriptors too.
    private static func requireLocal(_ path: String) throws {
        var entries: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&entries,MNT_NOWAIT)
        guard count > 0, let entries else { throw AccessError.unsafe }
        defer { free(entries) }
        let candidate = path.lowercased()
        for entry in UnsafeBufferPointer(start:entries,count:Int(count)) {
            let flags = entry.f_flags
            guard flags & UInt32(MNT_LOCAL) == 0 || flags & UInt32(MNT_AUTOMOUNTED) != 0 else { continue }
            let mount = withUnsafeBytes(of:entry.f_mntonname) {
                String(decoding:$0.prefix(while:{ $0 != 0 }),as:UTF8.self).lowercased()
            }
            if mount == "/" || candidate == mount || candidate.hasPrefix(mount+"/") { throw AccessError.unsafe }
        }
    }

    private static func accessFailure() -> AccessError { errno == ENOENT ? .missing : .unsafe }

    private static func fingerprint(_ path: String, project: URL) throws -> String {
        let root = try projectDirectory(project)
        let prefix = "/" + root.joined(separator:"/")
        try requireLocal(prefix+"/"+path)
        let flags = O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY
        var fd = open(prefix,flags | O_DIRECTORY)
        guard fd >= 0 else { throw accessFailure() }
        defer { close(fd) }
        var volume = statfs()
        guard fstatfs(fd,&volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else { throw AccessError.unsafe }
        var projectInfo = stat()
        let projectExists = fstatat(fd,project.lastPathComponent,&projectInfo,AT_SYMLINK_NOFOLLOW) == 0
        if projectExists {
            guard projectInfo.st_mode & S_IFMT == S_IFREG else { throw AccessError.unsafe }
        } else if errno != ENOENT { throw AccessError.unsafe }
        guard path.caseInsensitiveCompare(project.lastPathComponent) != .orderedSame else { throw AccessError.unsafe }

        // Pin each directory descriptor. Preflight the type to avoid opening
        // devices or FIFOs and verify identity again after the open.
        var names = path.split(separator:"/").map(String.init)
        var index = 0, checkingManifest = false
        var before = stat()
        while index < names.count {
            let name = names[index]
            var entry = stat()
            guard fstatat(fd,name,&entry,AT_SYMLINK_NOFOLLOW) == 0 else { throw accessFailure() }
            let isDirectory = entry.st_mode & S_IFMT == S_IFDIR
            guard entry.st_flags & UInt32(SF_DATALESS) == 0,
                  entry.st_mode & S_IFMT == S_IFREG || isDirectory else { throw AccessError.unsafe }
            if isDirectory && index == names.count-1 {
                guard !checkingManifest else { throw AccessError.unsafe }
                checkingManifest = true
                names.append("manifest.json")
            }
            guard isDirectory == (index < names.count-1) else { throw AccessError.unsafe }
            let child = openat(fd,name,flags | (isDirectory ? O_DIRECTORY : 0))
            guard child >= 0 else { throw accessFailure() }
            close(fd)
            fd = child
            guard fstat(fd,&before) == 0, before.st_dev == entry.st_dev, before.st_ino == entry.st_ino,
                  fstatfs(fd,&volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else {
                throw AccessError.unsafe
            }
            index += 1
        }
        guard before.st_mode & S_IFMT == S_IFREG, before.st_nlink == 1,
              before.st_flags & UInt32(SF_DATALESS) == 0,
              !projectExists || before.st_dev != projectInfo.st_dev || before.st_ino != projectInfo.st_ino
        else { throw AccessError.unsafe }

        var hash = SHA256()
        var buffer = [UInt8](repeating:0,count:64*1024)
        var remaining = before.st_size
        while remaining > 0 {
            let n = buffer.withUnsafeMutableBytes { bytes in
                Darwin.read(fd,bytes.baseAddress,min(bytes.count,Int(remaining)))
            }
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw AccessError.unsafe }
            buffer.withUnsafeBytes { hash.update(bufferPointer:UnsafeRawBufferPointer(rebasing:$0[..<n])) }
            remaining -= off_t(n)
        }
        // Also check the path after hashing. A renamed parent or a replaced
        // asset must never silently pin just the old, still-open descriptor.
        var after = stat(), named = stat()
        let finalPath = prefix + "/" + names.joined(separator:"/")
        guard fstatat(AT_FDCWD,finalPath,&named,AT_SYMLINK_NOFOLLOW_ANY) == 0 else { throw accessFailure() }
        guard named.st_dev == before.st_dev, named.st_ino == before.st_ino,
              fstat(fd,&after) == 0, after.st_nlink == 1, after.st_size == before.st_size,
              after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec,
              after.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec,
              after.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec else { throw AccessError.unsafe }
        return hash.finalize().map { String(format:"%02x",$0) }.joined()
    }
}

// Validate untrusted envelopes on decode, and never encode an unsafe path.
extension HistoryReference {
    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy:CodingKeys.self)
        self.init(kind:try fields.decode(String.self,forKey:.kind),
                  role:try fields.decode(String.self,forKey:.role),
                  path:try fields.decode(String.self,forKey:.path),
                  sha256:try fields.decode(String.self,forKey:.sha256))
        try validate()
    }

    public func encode(to encoder: Encoder) throws {
        try validate()
        var fields = encoder.container(keyedBy:CodingKeys.self)
        try fields.encode(kind,forKey:.kind)
        try fields.encode(role,forKey:.role)
        try fields.encode(path,forKey:.path)
        try fields.encode(sha256,forKey:.sha256)
    }
}
