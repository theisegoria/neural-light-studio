import Foundation
import Network
import Testing
@testable import CompanionLink

/// One TLS identity for the whole run: making an RSA-3072 key takes a second or two.
private enum Shared {
    static let folder = FileManager.default.temporaryDirectory.appendingPathComponent("companion-link-identity-" + UUID().uuidString)
    static let secrets = MemorySecretStore()
    static let identity = Result { try LinkIdentity.loadOrCreate(folder: folder, secrets: secrets, commonName: "Companion Link Test") }
}

private final class Log<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items = [T]()
    func add(_ item: T) { lock.lock(); items.append(item); lock.unlock() }
    var all: [T] { lock.lock(); defer { lock.unlock() }; return items }
}

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var offset = 0.0
    func advance(_ seconds: Double) { lock.lock(); offset += seconds; lock.unlock() }
    var now: Date { lock.lock(); defer { lock.unlock() }; return Date().addingTimeInterval(offset) }
}

private struct Rig {
    let host: LinkHost
    let endpoint: NWEndpoint
    let inbox: URL
    let source: URL
    let files: [LinkFile]
    let offers = Log<LinkOffer>()
    let saved = Log<URL>()
    let clock = Clock()
    static let format = "test.bundle", captureId = "0F1E2D3C-4B5A-4978-8695-A4B3C2D1E0F9"

    init(approve: Bool = true, approvalSeconds: Double? = nil, decisionDelay: Double = 0) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("companion-link-" + UUID().uuidString)
        inbox = root.appendingPathComponent("inbox")
        source = root.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: source.appendingPathComponent("sub"), withIntermediateDirectories: true)
        var generator = SystemRandomNumberGenerator()
        var list = [LinkFile]()
        for (path, size) in [("manifest.json", 700), ("sub/frames.bin", 3 << 20), ("empty.bin", 0), ("audio.wav", (1 << 20) + 17)] {
            var data = Data(count: size)
            for index in stride(from: 0, to: size, by: 4099) { data[index] = UInt8.random(in: .min ... .max, using: &generator) }
            try data.write(to: source.appendingPathComponent(path))
            list.append(LinkFile(path: path, bytes: Int64(size), sha256: CompanionLink.sha256(data)))
        }
        files = list
        let identity = try Shared.identity.get()
        var configuration = LinkHost.Configuration(instance: UUID(), studio: "test-studio", name: "Test Mac",
                                                   accepts: [Rig.format: "testbundle"], live: ["test.live"], inbox: inbox)
        configuration.advertise = false
        configuration.loopbackOnly = true
        if let approvalSeconds { configuration.approvalSeconds = approvalSeconds }
        let offers = offers, clock = clock
        host = LinkHost(identity: identity.identity, leafSHA256: identity.leafSHA256, configuration: configuration, now: { clock.now }) { offer in
            offers.add(offer)
            if decisionDelay > 0 { try? await Task.sleep(nanoseconds: UInt64(decisionDelay * 1e9)) }
            return approve
        }
        let saved = saved
        host.onBundle { url, _ in saved.add(url) }
        let port = try await host.start()
        endpoint = .hostPort(host: "127.0.0.1", port: try #require(NWEndpoint.Port(rawValue: port)))
    }

    func send(_ code: PairingCode, files override: [LinkFile]? = nil, now: Date = Date()) async throws -> LinkAck {
        try await LinkClient.send(bundle: source, format: Rig.format, captureId: Rig.captureId, files: override ?? files,
                                  to: endpoint, code: code, now: now)
    }

    /// Everything in the inbox, hidden entries included, after the host has finished with the connection.
    func leftovers() async throws -> [String] {
        try await Task.sleep(nanoseconds: 300_000_000)
        return try FileManager.default.contentsOfDirectory(atPath: inbox.path).sorted()
    }

    func finish() {
        host.stop()
        try? FileManager.default.removeItem(at: inbox.deletingLastPathComponent())
    }

    func failure(_ work: () async throws -> LinkAck) async -> String {
        do { _ = try await work(); return "no error" } catch { return error.localizedDescription }
    }
}

@Test func loopbackMovesABundleChecksHashesAndAsksOnce() async throws {
    let rig = try await Rig()
    defer { rig.finish() }
    let code = rig.host.newPairingCode()
    try code.validate()
    #expect(code.leafSHA256 == rig.host.leafSHA256 && code.studio == "test-studio" && code.name == "Test Mac")
    let ack = try await rig.send(code)
    #expect(ack == LinkAck(ok: true, captureId: Rig.captureId))
    let bundle = rig.inbox.appendingPathComponent(Rig.captureId.lowercased() + ".testbundle")
    for file in rig.files {
        let data = try Data(contentsOf: bundle.appendingPathComponent(file.path))
        #expect(Int64(data.count) == file.bytes && CompanionLink.sha256(data) == file.sha256, "\(file.path)")
    }
    #expect(rig.offers.all == [LinkOffer(kind: .bundle, format: Rig.format, captureId: Rig.captureId, files: rig.files)])
    #expect(rig.offers.all.first?.totalBytes == Int64(700 + (3 << 20) + (1 << 20) + 17))
    #expect(try await rig.leftovers() == [bundle.lastPathComponent])
    #expect(rig.saved.all.map(\.lastPathComponent) == [bundle.lastPathComponent])
    // The token worked once. The same code again is refused, and so is the same capture with a new code.
    #expect(await rig.failure { try await rig.send(code) } == "The pairing code is not valid for this Mac.")
    #expect(await rig.failure { try await rig.send(rig.host.newPairingCode()) } == "This capture is already on the Mac.")
    #expect(rig.offers.all.count == 1)
}

@Test func aWrongTokenIsRefusedAndLeavesNothing() async throws {
    let rig = try await Rig()
    defer { rig.finish() }
    var code = rig.host.newPairingCode()
    code.token = CompanionLink.randomToken()
    #expect(await rig.failure { try await rig.send(code) } == "The pairing code is not valid for this Mac.")
    #expect(try await rig.leftovers().isEmpty && rig.offers.all.isEmpty && rig.saved.all.isEmpty)
}

@Test func aWrongPinFailsBeforeAnyByteIsSent() async throws {
    let rig = try await Rig()
    defer { rig.finish() }
    var code = rig.host.newPairingCode()
    code.leafSHA256 = String(code.leafSHA256.dropLast()) + (code.leafSHA256.hasSuffix("0") ? "1" : "0")
    let message = await rig.failure { try await rig.send(code) }
    #expect(message.hasPrefix("The Mac's certificate does not match the pairing code"), "\(message)")
    #expect(try await rig.leftovers().isEmpty && rig.offers.all.isEmpty && rig.saved.all.isEmpty)
}

@Test func anExpiredCodeIsRefusedByBothSides() async throws {
    let rig = try await Rig()
    defer { rig.finish() }
    let code = rig.host.newPairingCode()
    let issued = Date()
    rig.clock.advance(CompanionLink.pairingSeconds + 1)
    // The phone refuses an expired code itself.
    #expect(await rig.failure { try await rig.send(code, now: issued.addingTimeInterval(301)) } == "The pairing code has expired. Show a new one on the Mac.")
    // A phone with a slow clock still gets the Mac's refusal.
    #expect(await rig.failure { try await rig.send(code, now: issued) } == "The pairing code has expired. Show a new one on the Mac.")
    #expect(try await rig.leftovers().isEmpty && rig.offers.all.isEmpty)
}

@Test func aDeclinedBundleLeavesNothingAndUsesUpTheToken() async throws {
    let rig = try await Rig(approve: false)
    defer { rig.finish() }
    let code = rig.host.newPairingCode()
    #expect(await rig.failure { try await rig.send(code) } == "The request was declined on the Mac.")
    #expect(await rig.failure { try await rig.send(code) } == "The pairing code is not valid for this Mac.")
    #expect(try await rig.leftovers().isEmpty && rig.offers.all.count == 1 && rig.saved.all.isEmpty)
}

@Test func aFileThatDoesNotMatchItsHashLeavesNothing() async throws {
    let rig = try await Rig()
    defer { rig.finish() }
    var files = rig.files
    files[1].sha256 = String(repeating: "0", count: 64)
    #expect(await rig.failure { try await rig.send(rig.host.newPairingCode(), files: files) }
            == "SHA-256 mismatch for sub/frames.bin: the file does not match the header.")
    #expect(try await rig.leftovers().isEmpty && rig.saved.all.isEmpty)
}

@Test func anUnansweredApprovalTimesOutAndLeavesNothing() async throws {
    let rig = try await Rig(approvalSeconds: 0.4, decisionDelay: 3)
    defer { rig.finish() }
    let started = Date()
    let message = await rig.failure { try await rig.send(rig.host.newPairingCode()) }
    #expect(message != "no error" && Date().timeIntervalSince(started) < 2.5, "\(message)")
    #expect(try await rig.leftovers().isEmpty && rig.saved.all.isEmpty)
}

@Test func liveEventsTravelBothWaysInOrder() async throws {
    let rig = try await Rig()
    defer { rig.finish() }
    rig.host.onLive { session, offer in
        #expect(offer.kind == .live && offer.format == "test.live")
        Task {
            // The Mac answers every event with the same bytes.
            do { for try await event in session.events { try await session.send(event) } }
            catch { Issue.record("the Mac could not answer an event: \(error)") }
        }
    }
    await #expect(throws: LinkError("This studio does not take live other.live.")) {
        _ = try await LinkClient.live(format: "other.live", to: rig.endpoint, code: rig.host.newPairingCode())
    }
    let session = try await LinkClient.live(format: "test.live", to: rig.endpoint, code: rig.host.newPairingCode())
    for index in 0..<200 { try await session.send(Data(#"{"type":"event","n":\#(index)}"#.utf8)) }
    var seen = 0
    for try await event in session.events {
        #expect(event == Data(#"{"type":"event","n":\#(seen)}"#.utf8))
        seen += 1
        if seen == 200 { break }
    }
    #expect(seen == 200)
    await #expect(throws: LinkError.self) { try await session.send(Data(count: CompanionLink.eventLimit + 1)) }
    session.close()
}

@Test func pairingCodesHeadersAndTrustAreValidated() throws {
    let hash = String(repeating: "ab", count: 32), token = CompanionLink.randomToken()
    #expect(token.utf8.count == 43 && token != CompanionLink.randomToken())
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let code = PairingCode(leafSHA256: hash, token: token, expires: now.addingTimeInterval(300), instance: "I", name: "Studio Mac", studio: "face-animation")
    try code.validate(now: now)
    #expect(try PairingCode.decode(code.encoded()) == code && code.expiresAt == "2027-01-15T08:05:00Z")
    #expect(String(decoding: try code.encoded(), as: UTF8.self).hasPrefix(#"{"expiresAt":"2027-01-15T08:05:00Z","instance":"I","leafSHA256":"abab"#))
    // The five fields the pairing QR must hold are enough on their own.
    let minimal = #"{"version":1,"service":"_studiocompanion._tcp","leafSHA256":"\#(hash)","token":"\#(token)","expiresAt":"2027-01-15T08:05:00Z"}"#
    try PairingCode.decode(Data(minimal.utf8)).validate(now: now)
    func refused(_ change: (inout PairingCode) -> Void, at time: Date = now) -> String {
        var copy = code
        change(&copy)
        do { try copy.validate(now: time); return "accepted" } catch { return error.localizedDescription }
    }
    #expect(refused({ $0.version = 2 }) == "The pairing code is version 2, but this app speaks version 1.")
    #expect(refused({ $0.service = "_materiallab._tcp" }) == "The pairing code is for another service.")
    #expect(refused({ $0.leafSHA256 = hash.uppercased() }) == "The pairing code has no valid certificate hash.")
    #expect(refused({ $0.token = "short" }) == "The pairing code has no valid token.")
    #expect(refused({ $0.expiresAt = "soon" }) == "The pairing code has no valid expiry time.")
    #expect(refused({ _ in }, at: now.addingTimeInterval(300)) == "The pairing code has expired. Show a new one on the Mac.")
    #expect(throws: LinkError("This is not a studio pairing code.")) { try PairingCode.decode(Data("hello".utf8)) }

    func header(_ files: [LinkFile], id: String = Rig.captureId) -> LinkHeader { LinkHeader(bundle: "f", token: token, captureId: id, files: files) }
    try header([LinkFile(path: "a/b.bin", bytes: 1, sha256: hash)]).validate()
    for path in ["../x", "/x", "a//b", "a/./b", "a\\b", "", "a/..", "x\u{0}"] {
        #expect(throws: LinkError.self) { try header([LinkFile(path: path, bytes: 1, sha256: hash)]).validate() }
    }
    #expect(throws: LinkError.self) { try header([LinkFile(path: "a", bytes: 1, sha256: hash), LinkFile(path: "A", bytes: 1, sha256: hash)]).validate() }
    #expect(throws: LinkError.self) { try header([LinkFile(path: "a", bytes: (1 << 30) + 1, sha256: hash)]).validate() }
    #expect(throws: LinkError.self) { try header([LinkFile(path: "a", bytes: 1 << 30, sha256: hash), LinkFile(path: "b", bytes: 1, sha256: hash)]).validate() }
    #expect(throws: LinkError.self) { try header([LinkFile(path: "a", bytes: 1, sha256: "xyz")]).validate() }
    #expect(throws: LinkError.self) { try header([]).validate() }
    #expect(throws: LinkError.self) { try header([LinkFile(path: "a", bytes: 1, sha256: hash)], id: "../../etc").validate() }
    #expect(CompanionLink.constantTimeEqual("abc", "abc") && !CompanionLink.constantTimeEqual("abc", "abd") && !CompanionLink.constantTimeEqual("abc", "abcd"))
    #expect(CompanionLink.fileSeconds(0) == 30 && CompanionLink.fileSeconds(80 << 20) == 40)
    #expect(LinkChannel.prefix(0x01020304) == Data([1, 2, 3, 4]))

    let trusted = TrustedMacs(store: MemorySecretStore())
    #expect(try trusted.all().isEmpty)
    try trusted.trust(code, now: now)
    #expect(try trusted.isTrusted(hash) && trusted.all().map(\.name) == ["Studio Mac"])
    // The same Mac with a new certificate replaces its old entry: the old pin stops working.
    let renewed = PairingCode(leafSHA256: String(repeating: "cd", count: 32), token: token, expires: now.addingTimeInterval(300), instance: "I", name: "Studio Mac")
    try trusted.trust(renewed, now: now.addingTimeInterval(10))
    #expect(try !trusted.isTrusted(hash) && trusted.all().count == 1)
    #expect(throws: LinkError.self) { try trusted.trust(code, now: now.addingTimeInterval(301)) }
    try trusted.revoke(renewed.leafSHA256)
    #expect(try trusted.all().isEmpty)
}

@Test func theIdentityIsStableAndNeedsItsPassphrase() throws {
    let first = try Shared.identity.get()
    #expect(first.leafSHA256.utf8.count == 64)
    let again = try LinkIdentity.loadOrCreate(folder: Shared.folder, secrets: Shared.secrets, commonName: "ignored")
    #expect(again.leafSHA256 == first.leafSHA256)
    #expect(try FileManager.default.contentsOfDirectory(atPath: Shared.folder.path) == ["identity.p12"])
    let permissions = try FileManager.default.attributesOfItem(atPath: Shared.folder.appendingPathComponent("identity.p12").path)[.posixPermissions] as? Int
    #expect(permissions == 0o600)
    #expect(throws: LinkError.self) { try LinkIdentity.loadOrCreate(folder: Shared.folder, secrets: MemorySecretStore(), commonName: "x") }
    #expect(throws: LinkError.self) { try LinkIdentity.read(pkcs12: Data("not a p12".utf8), passphrase: "x") }
}

@Test func companionLinkErrorsKeepNumbersPlain() {
    #expect(LinkError("A frame of \(12345) bytes.").message == "A frame of 12345 bytes.")
}
