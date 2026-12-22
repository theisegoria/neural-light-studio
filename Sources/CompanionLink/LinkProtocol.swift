// CompanionLink 1.0: the local link between a studio's iPhone companion app and the studio on a Mac.
//
// This target is shared by every studio as a pinned copy. Do not edit a copy: the files are listed with their
// SHA-256 in script/companion-link-1.0.sha256 and must match byte for byte across the suite.
//
// Transport: TLS 1.2 or later over TCP (Network.framework). There is no plaintext mode and no resumption.
// Discovery: Bonjour service `_studiocompanion._tcp`, TXT keys `version=1`, `instance=<Mac pairing UUID>`,
//   `studio=<cli name>`, `accepts=<comma-separated bundle formats>`. Discovery does not establish trust.
// Trust: the Mac owns a self-signed RSA-3072 certificate. It shows a pairing code (as a QR) holding the SHA-256
//   of that certificate and a one-time token. The phone accepts a TLS peer only if its leaf certificate has that
//   hash, checked in the TLS verify block before any byte is sent.
// Framing: every message is a 4-byte unsigned big-endian length followed by that many bytes.
//   1. phone → Mac  header, UTF-8 JSON, at most 1 MiB:
//        {"type":"bundle","token":…,"format":…,"captureId":…,"files":[{"path":…,"bytes":…,"sha256":…}]}
//        {"type":"live","token":…,"format":…}
//   2. The Mac checks the token in constant time and asks its user once. It reads nothing more until then.
//   3. bundle: phone → Mac  one frame per file, in header order, each exactly `bytes` long and at most 1 GiB.
//      The Mac checks every hash, moves the finished bundle into place in one rename, and answers with one
//      frame {"ok":true,"captureId":…} or {"ok":false,"error":…}, then closes.
//      live: the Mac answers {"ok":true} or {"ok":false,"error":…}. After `ok`, either side may send
//      {"type":"event",…} frames of at most 64 KiB until one side closes. Each studio defines its own events.
// Limits on the Mac: 2 connections at once, 30 s from accept to header, 120 s for approval, then for each file
//   30 s plus 1 s per 8 MiB. A token is used once: approval or refusal consumes it. A transfer that stops early
//   leaves nothing behind.

import Foundation
import CryptoKit

public enum CompanionLink {
    public static let version = 1
    public static let serviceType = "_studiocompanion._tcp"
    public static let headerLimit = 1 << 20
    public static let fileLimit: Int64 = 1 << 30
    public static let bundleLimit: Int64 = 1 << 30
    public static let eventLimit = 64 << 10
    public static let fileCountLimit = 256
    public static let connectionLimit = 2
    public static let headerSeconds = 30.0
    public static let approvalSeconds = 120.0
    public static let pairingSeconds = 300.0

    /// Seconds allowed for one file of `bytes`: 30 s plus 1 s per 8 MiB.
    public static func fileSeconds(_ bytes: Int64) -> Double { 30 + Double(bytes) / Double(8 << 20) }

    /// 32 random bytes as base64url without padding: 43 characters.
    public static func randomToken() -> String {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        return base64URL(Data(bytes))
    }

    public static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    public static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Compares two secrets without stopping at the first difference.
    public static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let x = Array(SHA256.hash(data: Data(a.utf8))), y = Array(SHA256.hash(data: Data(b.utf8)))
        var difference: UInt8 = 0
        for index in 0..<x.count { difference |= x[index] ^ y[index] }
        return difference == 0
    }

    static func isHash(_ text: String) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// A plain relative path: no empty, `.` or `..` component, no backslash, no leading slash.
    static func isSafe(path: String) -> Bool {
        guard !path.isEmpty, path.utf8.count <= 255, !path.hasPrefix("/"), !path.contains("\\"),
              !path.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else { return false }
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}

public struct LinkError: Error, LocalizedError, Equatable, Sendable {
    public let message: String
    /// A literal is looked up in the app's string catalog. The command-line
    /// tool has no catalog and prints the English text. The fixed locale leaves
    /// numbers as 1234, not 1,234, in every region.
    public init(_ message: String.LocalizationValue) {
        self.message = String(localized:message,locale:Locale(identifier:"en_US_POSIX"))
    }
    public init(verbatim message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// What the Mac shows as a QR code and the phone scans.
public struct PairingCode: Codable, Equatable, Sendable {
    public var version: Int
    public var service: String
    public var leafSHA256: String
    public var token: String
    public var expiresAt: String
    /// Optional, so the phone can name the Mac and find it among several: not part of trust.
    public var instance: String?
    public var name: String?
    public var studio: String?

    public init(leafSHA256: String, token: String, expires: Date, instance: String? = nil, name: String? = nil, studio: String? = nil) {
        version = CompanionLink.version
        service = CompanionLink.serviceType
        self.leafSHA256 = leafSHA256
        self.token = token
        expiresAt = CompanionLink.timestamp(expires)
        self.instance = instance
        self.name = name
        self.studio = studio
    }

    public var expiration: Date? { ISO8601DateFormatter().date(from: expiresAt) }

    /// The text of the QR code: compact JSON with sorted keys.
    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> PairingCode {
        guard data.count <= 4096, let code = try? JSONDecoder().decode(PairingCode.self, from: data) else {
            throw LinkError("This is not a studio pairing code.")
        }
        return code
    }

    /// Throws unless the code is one this version understands and has not expired.
    public func validate(now: Date = Date()) throws {
        guard version == CompanionLink.version else {
            throw LinkError("The pairing code is version \(version), but this app speaks version \(CompanionLink.version).")
        }
        guard service == CompanionLink.serviceType else { throw LinkError("The pairing code is for another service.") }
        guard CompanionLink.isHash(leafSHA256) else { throw LinkError("The pairing code has no valid certificate hash.") }
        guard token.utf8.count == 43, token.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 == 45 || $0 == 95 }) else {
            throw LinkError("The pairing code has no valid token.")
        }
        guard let expiration else { throw LinkError("The pairing code has no valid expiry time.") }
        guard expiration > now else { throw LinkError("The pairing code has expired. Show a new one on the Mac.") }
    }
}

public struct LinkFile: Codable, Equatable, Sendable {
    public var path: String
    public var bytes: Int64
    public var sha256: String
    public init(path: String, bytes: Int64, sha256: String) {
        self.path = path
        self.bytes = bytes
        self.sha256 = sha256
    }
}

/// The first frame on a connection.
public struct LinkHeader: Codable, Equatable, Sendable {
    public var type: String
    public var token: String
    public var format: String
    public var captureId: String?
    public var files: [LinkFile]?

    public init(bundle format: String, token: String, captureId: String, files: [LinkFile]) {
        type = "bundle"
        self.token = token
        self.format = format
        self.captureId = captureId
        self.files = files
    }

    public init(live format: String, token: String) {
        type = "live"
        self.token = token
        self.format = format
    }

    public var totalBytes: Int64 { (files ?? []).reduce(0) { $0 + $1.bytes } }

    /// Throws unless the header is complete and safe to act on.
    public func validate() throws {
        guard type == "bundle" || type == "live" else { throw LinkError("Unknown request type \(type).") }
        guard !format.isEmpty, format.utf8.count <= 128 else { throw LinkError("The request names no format.") }
        guard type == "bundle" else { return }
        guard let captureId, let id = UUID(uuidString: captureId), id.uuidString.lowercased() == captureId.lowercased() else {
            throw LinkError("The capture id is not a UUID.")
        }
        guard let files, !files.isEmpty, files.count <= CompanionLink.fileCountLimit else {
            throw LinkError("The capture lists no files, or more than \(CompanionLink.fileCountLimit).")
        }
        var seen = Set<String>()
        for file in files {
            guard CompanionLink.isSafe(path: file.path), seen.insert(file.path.lowercased()).inserted else {
                throw LinkError("The capture names an unsafe or repeated file path.")
            }
            guard file.bytes >= 0, file.bytes <= CompanionLink.fileLimit else { throw LinkError("\(file.path) is larger than 1 GiB.") }
            guard CompanionLink.isHash(file.sha256) else { throw LinkError("\(file.path) has no valid SHA-256.") }
        }
        guard totalBytes <= CompanionLink.bundleLimit else { throw LinkError("The capture is larger than 1 GiB.") }
    }
}

public struct LinkAck: Codable, Equatable, Sendable {
    public var ok: Bool
    public var captureId: String?
    public var error: String?
    public init(ok: Bool, captureId: String? = nil, error: String? = nil) {
        self.ok = ok
        self.captureId = captureId
        self.error = error
    }
}

/// What the Mac's user is asked to approve.
public struct LinkOffer: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case bundle, live }
    public let kind: Kind
    public let format: String
    public let captureId: String?
    public let files: [LinkFile]
    public var totalBytes: Int64 { files.reduce(0) { $0 + $1.bytes } }
}
