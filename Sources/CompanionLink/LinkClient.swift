import Foundation
import Network

/// A studio found on the local network. Finding it does not make it trusted.
public struct LinkPeer: Equatable, Sendable, Identifiable {
    public let name: String
    public let instance: String
    public let studio: String
    public let accepts: [String]
    public let endpoint: NWEndpoint
    public var id: String { instance.isEmpty ? name : instance }
}

/// Looks for studios advertising `_studiocompanion._tcp`.
public final class LinkBrowser: @unchecked Sendable {
    private let browser: NWBrowser
    private let queue = DispatchQueue(label: "companion-link.browser")

    public init() {
        browser = NWBrowser(for: .bonjourWithTXTRecord(type: CompanionLink.serviceType, domain: nil), using: NWParameters())
    }

    /// Calls `update` with the current list whenever it changes.
    public func start(_ update: @escaping @Sendable ([LinkPeer]) -> Void) {
        browser.browseResultsChangedHandler = { results, _ in
            let peers = results.compactMap { result -> LinkPeer? in
                guard case .service(let name, _, _, _) = result.endpoint else { return nil }
                var record = NWTXTRecord()
                if case .bonjour(let found) = result.metadata { record = found }
                guard record["version"] == String(CompanionLink.version) else { return nil }
                return LinkPeer(name: name, instance: record["instance"] ?? "", studio: record["studio"] ?? "",
                                accepts: (record["accepts"] ?? "").split(separator: ",").map(String.init), endpoint: result.endpoint)
            }
            update(peers.sorted { $0.name < $1.name })
        }
        browser.start(queue: queue)
    }

    public func stop() { browser.cancel() }
}

/// The phone side.
public enum LinkClient {
    private static func connect(to endpoint: NWEndpoint, code: PairingCode, now: Date) async throws -> LinkChannel {
        try code.validate(now: now)
        let queue = DispatchQueue(label: "companion-link.client")
        let connection = NWConnection(to: endpoint, using: LinkTLS.client(pinning: code.leafSHA256, queue: queue))
        let channel = LinkChannel(connection, queue: queue)
        do { try await channel.open(seconds: 15) } catch {
            channel.close()
            throw error
        }
        return channel
    }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Result<Data, Error>?
        var value: Result<Data, Error>? {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); stored = newValue; lock.unlock() }
        }
    }

    private static func read(_ frame: Data) throws -> LinkAck {
        guard let ack = try? JSONDecoder().decode(LinkAck.self, from: frame) else { throw LinkError("The Mac's answer could not be read.") }
        guard ack.ok else { throw LinkError(verbatim: ack.error ?? String(localized: "The Mac refused the request.")) }
        return ack
    }

    /// Sends the files of one bundle folder and returns the Mac's acknowledgement.
    /// The files are read from `directory` at the paths in `files`.
    @discardableResult
    public static func send(bundle directory: URL, format: String, captureId: String, files: [LinkFile],
                            to endpoint: NWEndpoint, code: PairingCode, now: Date = Date()) async throws -> LinkAck {
        let header = LinkHeader(bundle: format, token: code.token, captureId: captureId, files: files)
        try header.validate()
        let channel = try await connect(to: endpoint, code: code, now: now)
        defer { channel.close() }
        try await channel.sendJSON(header)
        // The answer is awaited while the files go out, so a refusal is heard even if the Mac stops reading.
        let answer = Box()
        let reader = Task {
            do { answer.value = .success(try await channel.receiveFrame(limit: CompanionLink.headerLimit)) }
            catch { answer.value = .failure(error) }
        }
        var failure: Error?
        do {
            for file in files where answer.value == nil {
                try await channel.sendFile(directory.appendingPathComponent(file.path), bytes: file.bytes)
            }
        } catch { failure = error }
        let seconds = CompanionLink.approvalSeconds + files.reduce(30) { $0 + CompanionLink.fileSeconds($1.bytes) }
        let waited: Bool? = try? await channel.deadline(seconds, "The Mac did not answer in time.") { await reader.value; return true }
        switch answer.value {
        case .success(let frame): return try read(frame)
        case .failure(let error): throw failure ?? error
        case nil: throw failure ?? LinkError(waited == nil ? "The Mac did not answer in time." : "The Mac closed the connection.")
        }
    }

    /// Opens a live connection for small events. Returns once the Mac's user has approved it.
    public static func live(format: String, to endpoint: NWEndpoint, code: PairingCode, now: Date = Date()) async throws -> LinkSession {
        let header = LinkHeader(live: format, token: code.token)
        try header.validate()
        let channel = try await connect(to: endpoint, code: code, now: now)
        do {
            try await channel.sendJSON(header)
            let frame = try await channel.deadline(CompanionLink.approvalSeconds + 30, "The Mac did not answer in time.") {
                try await channel.receiveFrame(limit: CompanionLink.headerLimit)
            }
            _ = try read(frame)
        } catch {
            channel.close()
            throw error
        }
        let session = LinkSession(channel)
        Task { await session.run() }
        return session
    }
}
