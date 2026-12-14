import Foundation
import Security

/// The Mac's TLS identity: a self-signed RSA-3072 certificate kept as a PKCS#12 file whose passphrase is a secret.
public struct LinkIdentity: @unchecked Sendable {
    public let identity: SecIdentity
    /// Lowercase hexadecimal SHA-256 of the certificate in DER form.
    public let leafSHA256: String

    private static let account = "pkcs12-passphrase"

    /// Reads an identity from PKCS#12 bytes without adding anything to a keychain.
    public static func read(pkcs12: Data, passphrase: String) throws -> LinkIdentity {
        var items: CFArray?
        let options = [kSecImportExportPassphrase as String: passphrase, kSecImportToMemoryOnly as String: true] as [String: Any]
        let status = SecPKCS12Import(pkcs12 as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess, let record = (items as? [[String: Any]])?.first,
              let found = record[kSecImportItemIdentity as String] else {
            throw LinkError("The local TLS identity could not be read (\(status)).")
        }
        guard CFGetTypeID(found as CFTypeRef) == SecIdentityGetTypeID() else { throw LinkError("The local TLS identity is not an identity.") }
        let identity = unsafeDowncast(found as AnyObject, to: SecIdentity.self)
        var certificate: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess, let certificate else {
            throw LinkError("The local TLS identity has no certificate.")
        }
        return LinkIdentity(identity: identity, leafSHA256: CompanionLink.sha256(SecCertificateCopyData(certificate) as Data))
    }

    #if os(macOS)
    /// Loads the identity in `folder`, creating it on first use.
    /// The passphrase is saved before the file appears, so a crash never leaves a file nobody can open.
    public static func loadOrCreate(folder: URL, secrets: any LinkSecretStore, commonName: String) throws -> LinkIdentity {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = folder.appendingPathComponent("identity.p12")
        if fm.fileExists(atPath: file.path) {
            guard let saved = try secrets.read(account), let passphrase = String(data: saved, encoding: .utf8) else {
                throw LinkError("The local TLS identity exists but its passphrase is missing. Reset pairing to make a new identity.")
            }
            return try read(pkcs12: Data(contentsOf: file), passphrase: passphrase)
        }
        let passphrase = CompanionLink.randomToken()
        let work = folder.appendingPathComponent(".create-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: work) }
        let key = work.appendingPathComponent("key.pem"), certificate = work.appendingPathComponent("cert.pem")
        let secret = work.appendingPathComponent("pass.txt"), archive = work.appendingPathComponent("identity.p12")
        guard fm.createFile(atPath: secret.path, contents: Data(passphrase.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw LinkError("The local TLS identity could not be created.")
        }
        let subject = "/CN=" + commonName.filter { $0.isLetter || $0.isNumber || $0 == " " || $0 == "-" }
        try openssl(["req", "-newkey", "rsa:3072", "-x509", "-sha256", "-days", "3650", "-nodes", "-subj", subject,
                     "-keyout", key.path, "-out", certificate.path])
        try openssl(["pkcs12", "-export", "-inkey", key.path, "-in", certificate.path, "-out", archive.path,
                     "-passout", "file:\(secret.path)"])
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: archive.path)
        let made = try read(pkcs12: Data(contentsOf: archive), passphrase: passphrase)
        try secrets.write(Data(passphrase.utf8), account: account)
        try fm.moveItem(at: archive, to: file)
        return made
    }

    /// Forgets the identity. Every phone must pair again afterwards.
    public static func reset(folder: URL, secrets: any LinkSecretStore) throws {
        try secrets.delete(account)
        let file = folder.appendingPathComponent("identity.p12")
        if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
    }

    private static func openssl(_ arguments: [String]) throws {
        let process = Process(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        process.arguments = arguments
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { throw LinkError("The local TLS identity could not be created: \(error.localizedDescription)") }
        let text = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw LinkError("The local TLS identity could not be created: \(text.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }
    #endif
}
