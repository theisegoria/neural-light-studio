import Foundation
import Network
import CryptoKit
import Security

/// Async reading and writing of length-prefixed frames on one connection.
final class LinkChannel: @unchecked Sendable {
    let connection: NWConnection
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var waiters = [CheckedContinuation<Void, Error>]()
    private var state: NWConnection.State = .setup

    init(_ connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
    }

    /// Starts the connection and returns when TLS is up.
    func open(seconds: Double) async throws {
        connection.stateUpdateHandler = { [weak self] found in
            guard let self else { return }
            // A refused certificate leaves the connection waiting to retry. It will never succeed: fail now.
            var next = found
            if case .waiting(let error) = found, case .tls = error {
                next = .failed(error)
                self.connection.cancel()
            }
            self.lock.lock()
            if case .failed = self.state { self.lock.unlock(); return }
            self.state = next
            var resume = [CheckedContinuation<Void, Error>]()
            switch next {
            case .ready, .failed, .cancelled: resume = self.waiters; self.waiters = []
            default: break
            }
            self.lock.unlock()
            for waiter in resume {
                if case .ready = next { waiter.resume() } else { waiter.resume(throwing: LinkChannel.describe(next)) }
            }
        }
        connection.start(queue: queue)
        try await deadline(seconds, "The connection was not ready in time.") {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                self.lock.lock()
                switch self.state {
                case .ready: self.lock.unlock(); continuation.resume()
                case .failed, .cancelled: let state = self.state; self.lock.unlock(); continuation.resume(throwing: LinkChannel.describe(state))
                default: self.waiters.append(continuation); self.lock.unlock()
                }
            }
        }
    }

    private static func describe(_ state: NWConnection.State) -> LinkError {
        if case .failed(let error) = state {
            if case .tls = error { return LinkError("The Mac's certificate does not match the pairing code, or TLS failed (\(String(describing: error))).") }
            return LinkError("The connection failed (\(String(describing: error))).")
        }
        return LinkError("The connection was closed.")
    }

    func close() { connection.cancel() }

    /// Runs `work`, closing the connection and throwing `message` if it takes longer than `seconds`.
    /// The wait ends at the deadline even when `work` cannot be cancelled, such as a person deciding.
    func deadline<T: Sendable>(_ seconds: Double, _ message: String, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        let race = Race<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
                race.begin(continuation)
                let worker = Task {
                    do { race.finish(.success(try await work())) } catch { race.finish(.failure(error)) }
                }
                let timer = Task { [connection] in
                    do { try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000)) } catch { return }
                    if race.finish(.failure(LinkError(verbatim:message))) { connection.cancel() }
                }
                race.whenFinished { worker.cancel(); timer.cancel() }
            }
        } onCancel: {
            if race.finish(.failure(LinkError("The transfer was cancelled."))) { connection.cancel() }
        }
    }

    /// Reads and discards until the other side closes, for at most `seconds`, so a final frame is not lost to a reset.
    func drain(seconds: Double) async {
        _ = try? await deadline(seconds, "closed") { [connection] in
            while true {
                let more: Bool = try await withCheckedThrowingContinuation { continuation in
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { data, _, complete, error in
                        if error != nil || complete || data == nil { continuation.resume(returning: false) } else { continuation.resume(returning: true) }
                    }
                }
                if !more { return true }
            }
        }
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: LinkError("Sending failed (\(String(describing: error))).")) } else { continuation.resume() }
            })
        }
    }

    func receive(exactly count: Int) async throws -> Data {
        if count == 0 { return Data() }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if let data, data.count == count { continuation.resume(returning: data) }
                else if let error { continuation.resume(throwing: LinkError("Receiving failed (\(String(describing: error))).")) }
                else { continuation.resume(throwing: LinkError("The other side closed the connection.")) }
            }
        }
    }

    static func prefix(_ length: Int) -> Data {
        var big = UInt32(length).bigEndian
        return Data(bytes: &big, count: 4)
    }

    func sendFrame(_ payload: Data) async throws {
        guard payload.count <= Int(UInt32.max) else { throw LinkError("The frame is too large.") }
        try await send(LinkChannel.prefix(payload.count) + payload)
    }

    func receiveLength() async throws -> Int {
        let head = try await receive(exactly: 4)
        return head.reduce(0) { ($0 << 8) | Int($1) }
    }

    func receiveFrame(limit: Int) async throws -> Data {
        let length = try await receiveLength()
        guard length >= 1, length <= limit else { throw LinkError("A frame of \(length) bytes is outside the limit of \(limit).") }
        return try await receive(exactly: length)
    }

    func sendJSON<T: Encodable>(_ value: T) async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try await sendFrame(try encoder.encode(value))
    }

    /// Sends one file as one frame, reading it in pieces.
    func sendFile(_ url: URL, bytes: Int64) async throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try await send(LinkChannel.prefix(Int(bytes)))
        var left = bytes
        while left > 0 {
            guard let piece = try handle.read(upToCount: Int(min(left, 1 << 20))), !piece.isEmpty else {
                throw LinkError("\(url.lastPathComponent) is shorter than its listed size.")
            }
            try await send(piece)
            left -= Int64(piece.count)
        }
    }

    /// Receives one file frame into `url` and returns its SHA-256.
    func receiveFile(to url: URL, bytes: Int64) async throws -> String {
        let length = try await receiveLength()
        guard Int64(length) == bytes else { throw LinkError("\(url.lastPathComponent) arrived as \(length) bytes, but \(bytes) were listed.") }
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw LinkError("Could not create \(url.lastPathComponent).")
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        var hash = SHA256(), left = bytes
        while left > 0 {
            let piece = try await receive(exactly: Int(min(left, 1 << 20)))
            hash.update(data: piece)
            try handle.write(contentsOf: piece)
            left -= Int64(piece.count)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// The first result wins; later ones are dropped.
final class Race<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var early: Result<T, Error>?
    private var done = false
    private var cleanup: (() -> Void)?

    func begin(_ continuation: CheckedContinuation<T, Error>) {
        lock.lock()
        if let early { lock.unlock(); continuation.resume(with: early); return }
        self.continuation = continuation
        lock.unlock()
    }

    @discardableResult func finish(_ result: Result<T, Error>) -> Bool {
        lock.lock()
        if done { lock.unlock(); return false }
        done = true
        let waiting = continuation, after = cleanup
        continuation = nil
        cleanup = nil
        if waiting == nil { early = result }
        lock.unlock()
        waiting?.resume(with: result)
        after?()
        return true
    }

    func whenFinished(_ work: @escaping () -> Void) {
        lock.lock()
        if done { lock.unlock(); work(); return }
        cleanup = work
        lock.unlock()
    }
}

enum LinkTLS {
    /// Client parameters that accept exactly the certificate whose DER hashes to `leafSHA256`.
    static func client(pinning leafSHA256: String, queue: DispatchQueue) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, complete in
            let reference = sec_trust_copy_ref(trust).takeRetainedValue()
            guard let chain = SecTrustCopyCertificateChain(reference) as? [SecCertificate], let leaf = chain.first else {
                complete(false)
                return
            }
            let found = CompanionLink.sha256(SecCertificateCopyData(leaf) as Data)
            complete(CompanionLink.constantTimeEqual(found, leafSHA256))
        }, queue)
        return NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
    }

    static func server(identity: SecIdentity) throws -> NWParameters {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        guard let local = sec_identity_create(identity) else { throw LinkError("The TLS identity could not be used.") }
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, local)
        return NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
    }
}
