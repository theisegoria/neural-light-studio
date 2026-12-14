#if os(macOS)
import CaptureTransfer
import CompanionFormat
import CompanionFixtures
import CompanionLink
import struct CompanionLink.LinkError
import Foundation
import Network
import Testing
import StudioKit

@Test func pairingRequiresTheRightStudioAndInstance() throws {
    let now = Date()
    var code = PairingCode(leafSHA256: String(repeating: "aa", count: 32), token: CompanionLink.randomToken(),
                           expires: now.addingTimeInterval(300), instance: UUID().uuidString, studio: Studio.cli)
    func parse(_ value: PairingCode, at time: Date = now) throws -> PairingCode {
        try CaptureTransfer.pairingCode(String(decoding: value.encoded(), as: UTF8.self), now: time)
    }
    #expect(try parse(code) == code)
    #expect(throws: LinkError.self) { try parse(code, at: now.addingTimeInterval(301)) }
    code.studio = "another-studio"
    #expect(throws: LinkError.self) { try parse(code) }
    code.studio = Studio.cli
    code.instance = nil
    #expect(throws: LinkError.self) { try parse(code) }
}

@Test func companionRoundTripPreservesTheCaptureForImport() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let inbox = root.appendingPathComponent("received", isDirectory: true)
    try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let bundle = root.appendingPathComponent("Sample." + CaptureTransfer.fileExtension, isDirectory: true)
    _ = try SyntheticLightReference.write(to: bundle)
    try Data("local".utf8).write(to: bundle.appendingPathComponent("scratch.txt"))
    let sent = try CaptureTransfer(bundle: bundle)
    #expect(!sent.files.contains { $0.path == "scratch.txt" })
    #expect(sent.files.first?.path == CaptureBundle.manifestName)
    let identity = try LinkIdentity.loadOrCreate(folder: root.appendingPathComponent("identity"),
                                                 secrets: MemorySecretStore(), commonName: "Studio Test")
    var configuration = LinkHost.Configuration(instance: UUID(), studio: Studio.cli,
                                               accepts: CaptureTransfer.accepts, inbox: inbox)
    configuration.advertise = false
    configuration.loopbackOnly = true
    let host = LinkHost(identity: identity.identity, leafSHA256: identity.leafSHA256, configuration: configuration) { offer in
        (try? sent.verify(offer)) != nil
    }
    let port = try await host.start()
    defer { host.stop() }
    let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: try #require(NWEndpoint.Port(rawValue: port)))
    let ack = try await LinkClient.send(bundle: bundle, format: CaptureTransfer.format, captureId: sent.captureId,
                                        files: sent.files, to: endpoint, code: host.newPairingCode())
    #expect(ack.captureId == sent.captureId)
    let received = inbox.appendingPathComponent(sent.captureId.lowercased() + "." + CaptureTransfer.fileExtension)
    #expect(!fm.fileExists(atPath: received.appendingPathComponent("scratch.txt").path))
    #expect(try CaptureTransfer(bundle: received).files == sent.files)
    let project = root.appendingPathComponent("Received." + Studio.projectExtension)
    var history = try HistoryTimeline(data: Project().encoded(), tool: Studio.cli)
    history.enable()
    try history.encoded().write(to: project)
    let imported = try CaptureImport.run(bundle: received, project: project, role: nil)
    #expect(imported.captureId == sent.captureId && !imported.shots.isEmpty)
    let payload = try #require(sent.files.last)
    try Data([1]).write(to: received.appendingPathComponent(payload.path))
    #expect(throws: CaptureError.self) { try CaptureTransfer(bundle: received) }

    // Malformed counts must be rejected before arithmetic on untrusted dimensions or totals.
    let path = bundle.appendingPathComponent(CaptureBundle.manifestName)
    var manifest = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
    var entries = try #require(manifest["files"] as? [[String: Any]])
    entries[entries.count - 1]["bytes"] = Int.max
    manifest["files"] = entries
    try JSONSerialization.data(withJSONObject: manifest).write(to: path)
    #expect(throws: CaptureError.self) { try CaptureTransfer(bundle: bundle) }
}
#endif
