import Foundation
import Network
import Security

/// A live connection after approval: small JSON event frames in both directions.
public final class LinkSession: @unchecked Sendable {
    private let channel: LinkChannel
    private var continuation: AsyncThrowingStream<Data, Error>.Continuation?
    /// Incoming event frames, in order. The stream ends when either side closes.
    public let events: AsyncThrowingStream<Data, Error>

    init(_ channel: LinkChannel) {
        self.channel = channel
        var made: AsyncThrowingStream<Data, Error>.Continuation?
        events = AsyncThrowingStream(bufferingPolicy: .unbounded) { made = $0 }
        continuation = made
    }

    /// Sends one event: a JSON object whose `type` is `event`, at most 64 KiB.
    public func send(_ event: Data) async throws {
        guard !event.isEmpty, event.count <= CompanionLink.eventLimit else { throw LinkError("An event is at most 64 KiB.") }
        try await channel.sendFrame(event)
    }

    public func close() {
        channel.close()
        continuation?.finish()
    }

    /// Reads frames until the connection ends.
    func run() async {
        do {
            while true { continuation?.yield(try await channel.receiveFrame(limit: CompanionLink.eventLimit)) }
        } catch { continuation?.finish() }
        channel.close()
    }
}

/// The Mac side: listens, checks tokens, asks for approval and saves bundles.
public final class LinkHost: @unchecked Sendable {
    public struct Configuration: Sendable {
        /// The Mac's pairing UUID, stable across launches.
        public var instance: UUID
        /// The studio's command-line name, such as `face-animation`.
        public var studio: String
        /// The name shown to the phone. Nil lets Bonjour use the computer's name.
        public var name: String?
        /// Bundle formats this studio takes, each with the file extension of the saved package.
        public var accepts: [String: String]
        /// Live formats this studio takes.
        public var live: Set<String>
        /// Approved bundles are saved here as `<captureId>.<extension>`.
        public var inbox: URL
        public var advertise = true
        public var loopbackOnly = false
        public var headerSeconds = CompanionLink.headerSeconds
        public var approvalSeconds = CompanionLink.approvalSeconds

        public init(instance: UUID, studio: String, name: String? = nil, accepts: [String: String], live: Set<String> = [], inbox: URL) {
            self.instance = instance
            self.studio = studio
            self.name = name
            self.accepts = accepts
            self.live = live
            self.inbox = inbox
        }
    }

    public typealias Approval = @Sendable (LinkOffer) async -> Bool

    private let identity: SecIdentity
    public let leafSHA256: String
    public let configuration: Configuration
    private let approve: Approval
    private let now: @Sendable () -> Date
    private let queue = DispatchQueue(label: "companion-link.host")
    private let lock = NSLock()
    private var listener: NWListener?
    private var tokens = [String: Date]()
    private var connections = 0
    private var bundleHandler: (@Sendable (URL, LinkOffer) -> Void)?
    private var liveHandler: (@Sendable (LinkSession, LinkOffer) -> Void)?

    public init(identity: SecIdentity, leafSHA256: String, configuration: Configuration,
                now: @escaping @Sendable () -> Date = { Date() }, approve: @escaping Approval) {
        self.identity = identity
        self.leafSHA256 = leafSHA256
        self.configuration = configuration
        self.now = now
        self.approve = approve
    }

    /// Called after a bundle has been checked, approved and moved into the inbox.
    public func onBundle(_ handler: @escaping @Sendable (URL, LinkOffer) -> Void) {
        lock.lock(); bundleHandler = handler; lock.unlock()
    }

    /// Called when a live connection has been approved. The session stays open until one side closes it.
    public func onLive(_ handler: @escaping @Sendable (LinkSession, LinkOffer) -> Void) {
        lock.lock(); liveHandler = handler; lock.unlock()
    }

    /// Starts listening and returns the port.
    @discardableResult public func start() async throws -> UInt16 {
        let parameters = try LinkTLS.server(identity: identity)
        if configuration.loopbackOnly { parameters.requiredInterfaceType = .loopback }
        let listener = try NWListener(using: parameters)
        if configuration.advertise {
            var record = NWTXTRecord()
            record["version"] = String(CompanionLink.version)
            record["instance"] = configuration.instance.uuidString
            record["studio"] = configuration.studio
            record["accepts"] = (configuration.accepts.keys.sorted() + configuration.live.sorted().filter { configuration.accepts[$0] == nil }).joined(separator: ",")
            listener.service = NWListener.Service(name: configuration.name, type: CompanionLink.serviceType, txtRecord: record)
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            Task { await self.serve(connection) }
        }
        let race = Race<UInt16>()
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            race.begin(continuation)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: race.finish(.success(listener.port?.rawValue ?? 0))
                case .failed(let error): race.finish(.failure(LinkError("The Mac could not listen (\(String(describing: error))).")))
                case .cancelled: race.finish(.failure(LinkError("Listening was cancelled.")))
                default: break
                }
            }
            listener.start(queue: queue)
        }
        locked { self.listener = listener }
        return port
    }

    public func stop() {
        lock.lock()
        let old = listener
        listener = nil
        tokens = [:]
        lock.unlock()
        old?.cancel()
    }

    /// A new one-time code, valid for five minutes.
    public func newPairingCode() -> PairingCode {
        let token = CompanionLink.randomToken(), expires = now().addingTimeInterval(CompanionLink.pairingSeconds)
        lock.lock()
        // Old entries are kept for a while so that a late phone hears "expired", not "unknown".
        tokens = tokens.filter { $0.value.addingTimeInterval(3600) > now() }
        tokens[token] = expires
        lock.unlock()
        return PairingCode(leafSHA256: leafSHA256, token: token, expires: expires, instance: configuration.instance.uuidString,
                           name: configuration.name, studio: configuration.studio)
    }

    /// Makes every code shown so far useless.
    public func revokePairingCodes() {
        lock.lock(); tokens = [:]; lock.unlock()
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    private enum TokenState { case valid(String), expired, unknown }

    private func check(_ token: String) -> TokenState {
        lock.lock(); defer { lock.unlock() }
        var found: (String, Date)?
        // Every stored token is compared, so timing does not show which one matched.
        for (known, expires) in tokens where CompanionLink.constantTimeEqual(known, token) { found = (known, expires) }
        guard let found else { return .unknown }
        return found.1 > now() ? .valid(found.0) : .expired
    }

    /// True when the token was still unused.
    private func consume(_ token: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return tokens.removeValue(forKey: token) != nil
    }

    private func serve(_ connection: NWConnection) async {
        let allowed = locked { () -> Bool in
            guard connections < CompanionLink.connectionLimit else { return false }
            connections += 1
            return true
        }
        guard allowed else { connection.cancel(); return }
        let channel = LinkChannel(connection, queue: queue)
        var live = false
        do {
            try await channel.open(seconds: configuration.headerSeconds)
            let frame = try await channel.deadline(configuration.headerSeconds, "No request arrived in time.") {
                try await channel.receiveFrame(limit: CompanionLink.headerLimit)
            }
            guard let header = try? JSONDecoder().decode(LinkHeader.self, from: frame) else { throw LinkError("The request could not be read.") }
            try header.validate()
            let token: String
            switch check(header.token) {
            case .valid(let known): token = known
            case .expired: throw LinkError("The pairing code has expired. Show a new one on the Mac.")
            case .unknown: throw LinkError("The pairing code is not valid for this Mac.")
            }
            if header.type == "bundle" {
                try await receive(header, token: token, on: channel)
            } else {
                guard configuration.live.contains(header.format) else { throw LinkError("This studio does not take live \(header.format).") }
                let offer = LinkOffer(kind: .live, format: header.format, captureId: nil, files: [])
                try await decide(offer, token: token, on: channel)
                try await channel.sendJSON(LinkAck(ok: true))
                let handler = locked { liveHandler }
                let session = LinkSession(channel)
                handler?(session, offer)
                live = true
                await session.run()
            }
        } catch {
            let message = (error as? LinkError)?.message ?? error.localizedDescription
            if (try? await channel.sendJSON(LinkAck(ok: false, error: message))) != nil { await channel.drain(seconds: 5) }
        }
        if !live { await channel.drain(seconds: 5) }
        channel.close()
        locked { connections -= 1 }
    }

    /// Asks the Mac's user once. The answer uses up the token either way.
    private func decide(_ offer: LinkOffer, token: String, on channel: LinkChannel) async throws {
        let approve = approve
        let approved = try await channel.deadline(configuration.approvalSeconds, "Nobody approved the request on the Mac in time.") {
            await approve(offer)
        }
        guard consume(token) else { throw LinkError("The pairing code has already been used.") }
        guard approved else { throw LinkError("The request was declined on the Mac.") }
    }

    private func receive(_ header: LinkHeader, token: String, on channel: LinkChannel) async throws {
        guard let captureId = header.captureId, let files = header.files, let ext = configuration.accepts[header.format] else {
            throw LinkError("This studio does not take \(header.format).")
        }
        let fm = FileManager.default
        let destination = configuration.inbox.appendingPathComponent("\(captureId.lowercased()).\(ext)", isDirectory: true)
        guard !fm.fileExists(atPath: destination.path) else { throw LinkError("This capture is already on the Mac.") }
        let offer = LinkOffer(kind: .bundle, format: header.format, captureId: captureId, files: files)
        try await decide(offer, token: token, on: channel)
        // Nothing has been written until here. Everything from here is in one hidden folder until it is complete.
        let staging = configuration.inbox.appendingPathComponent(".incoming-\(UUID().uuidString)", isDirectory: true)
        let bundle = staging.appendingPathComponent(destination.lastPathComponent, isDirectory: true)
        try fm.createDirectory(at: bundle, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }
        for file in files {
            let url = bundle.appendingPathComponent(file.path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let hash = try await channel.deadline(CompanionLink.fileSeconds(file.bytes), "\(file.path) did not arrive in time.") {
                try await channel.receiveFile(to: url, bytes: file.bytes)
            }
            guard hash == file.sha256 else { throw LinkError("SHA-256 mismatch for \(file.path): the file does not match the header.") }
        }
        guard !fm.fileExists(atPath: destination.path) else { throw LinkError("This capture is already on the Mac.") }
        try fm.moveItem(at: bundle, to: destination)
        try await channel.sendJSON(LinkAck(ok: true, captureId: captureId))
        let handler = locked { bundleHandler }
        handler?(destination, offer)
    }
}
