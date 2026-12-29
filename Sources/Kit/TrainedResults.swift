import CryptoKit
import Darwin
import Foundation

/// Finished trainings on disk. A result stays when its window closes, its settings change or the app quits.
///
/// Each result is one file, named by its key: the SHA-256 of the inputs it was trained from. The file has a
/// short header and the weights, and appears in one step. There is no index that could disagree with the files.
/// Whether a result was exported is in the file name too.
///
/// This file is the same in every studio that trains. `current` is nil until the app's own delegate sets it, so
/// the command line, the tests and an app that only shows the editor keep nothing and ask nothing.
public final class TrainedResults: @unchecked Sendable {
    public struct Entry: Sendable, Equatable, Identifiable {
        public let key: String
        public let name: String
        public let finished: Date
        /// How long the training took.
        public let seconds: Double
        public let bytes: Int
        public let exported: Bool
        /// Nil while the result could not be written and is only in memory.
        public let file: URL?
        public var id: String { key }
    }

    private struct Header: Codable {
        static let current = 1
        var version = Header.current
        let key, name: String
        /// Seconds since 1970.
        let finished, seconds: Double
        let payloadBytes: Int
        let payloadSHA256: String
    }
    private struct HeaderVersion: Decodable { let version: Int }

    private struct Waiting {
        let header: Header
        let payload: Data
        var exported = false
    }

    private enum Start { case none, newer, header(Header,payload: Int) }
    private enum Content { case missing, newer, damaged, good(Header,Data) }
    private enum Suffix: String, CaseIterable { case trained, exported }

    public static let defaultCount = 100
    public static let defaultBytes = 1 << 30
    private static let magic = Data("STUDIOTR".utf8)

    private static let switchLock = NSLock()
    nonisolated(unsafe) private static var active: TrainedResults?
    /// The one switch. Nil: results live in memory only, and nothing asks before a training stops.
    public static var current: TrainedResults? {
        get { switchLock.withLock { active } }
        set { switchLock.withLock { active = newValue } }
    }

    /// Posted from any thread after a result was kept, exported or moved.
    public static let changed = Notification.Name("studio.trainedResults.changed")

    /// Where an app keeps its results.
    public static func folder(app: String) -> URL {
        URL.applicationSupportDirectory.appendingPathComponent(app,isDirectory:true)
            .appendingPathComponent("Trained Results",isDirectory:true)
    }

    public let directory: URL
    public let maximumCount: Int
    public let maximumBytes: Int
    private let discard: @Sendable (URL) throws -> Void
    private let lock = NSLock()
    private var waiting = [String:Waiting]()
    private var failure: String?

    /// Nothing is created before the first result. `discard` moves a file to the Trash.
    public init(directory: URL, maximumCount: Int = defaultCount, maximumBytes: Int = defaultBytes,
                discard: @escaping @Sendable (URL) throws -> Void = { try FileManager.default.trashItem(at:$0,resultingItemURL:nil) }) {
        self.directory = directory
        self.maximumCount = max(1,maximumCount)
        self.maximumBytes = max(1,maximumBytes)
        self.discard = discard
    }

    /// The key of a training: a name for the trainer and the version of its payload, then everything that reaches
    /// it. Each part is hashed by itself, so two parts can't run together.
    public static func key(_ trainer: String, _ inputs: [Data]) -> String {
        var hash = SHA256()
        for part in [Data(trainer.utf8)] + inputs { hash.update(data:Data(SHA256.hash(data:part))) }
        return hex(hash.finalize())
    }

    private static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format:"%02x",$0) }.joined()
    }

    private static func isKey(_ text: Substring) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }

    private func url(_ key: String, _ suffix: Suffix) -> URL {
        directory.appendingPathComponent(key + "." + suffix.rawValue,isDirectory:false)
    }

    /// A name that no key matches, for a file that must not be read as a result again.
    private func aside(_ key: String, _ suffix: String) -> URL {
        directory.appendingPathComponent(key + "-" + UUID().uuidString.prefix(8) + "." + suffix,isDirectory:false)
    }

    // MARK: Keeping

    /// Keeps a finished training. If it can't be written, it stays in memory, is listed in `unsaved` and is tried
    /// again with the next result. Returns whether it is on disk.
    @discardableResult
    public func store(_ payload: Data, key: String, name: String, seconds: Double, finished: Date = Date()) -> Bool {
        precondition(Self.isKey(key[...]),"Make the key with TrainedResults.key.")
        let header = Header(key:key,name:name,finished:finished.timeIntervalSince1970,seconds:seconds,
                            payloadBytes:payload.count,payloadSHA256:Self.hex(SHA256.hash(data:payload)))
        defer { post() }
        return lock.withLock {
            waiting[key] = Waiting(header:header,payload:payload)
            writeWaiting()
            return waiting[key] == nil
        }
    }

    /// Tries to write the results that are only in memory. True when none is left that was not exported.
    @discardableResult
    public func saveUnsaved() -> Bool {
        lock.withLock {
            writeWaiting()
            return waiting.values.allSatisfy(\.exported)
        }
    }

    private func post() { NotificationCenter.default.post(name:Self.changed,object:self) }

    private func writeWaiting() {
        guard !waiting.isEmpty else { return }
        failure = nil
        removeOldParts()
        for (key,item) in waiting.sorted(by:{ $0.value.header.finished < $1.value.header.finished }) {
            do {
                try write(item)
                waiting[key] = nil
            } catch { failure = error.localizedDescription }
        }
        trim()
    }

    private func write(_ item: Waiting) throws {
        let key = item.header.key
        // The same weights again don't make an exported result unexported.
        if !item.exported, case .good(let old,_) = read(url(key,.exported)), old.payloadSHA256 == item.header.payloadSHA256 { return }
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        let part = directory.appendingPathComponent("." + UUID().uuidString + ".part",isDirectory:false)
        guard FileManager.default.createFile(atPath:part.path,contents:nil) else { throw Self.posix() }
        do {
            let head = try JSONEncoder().encode(item.header)
            let file = try FileHandle(forWritingTo:part)
            defer { try? file.close() }
            var size = UInt32(head.count).littleEndian
            try file.write(contentsOf:Self.magic + Data(bytes:&size,count:4) + head)
            try file.write(contentsOf:item.payload)
            // The name must not appear before the weights are on the disk.
            try file.synchronize()
        } catch {
            unlink(part.path)
            throw error
        }
        let target = url(key,item.exported ? .exported : .trained)
        // Other weights for the same inputs that nobody exported: they go to the Trash, after the new ones are in place.
        // A file that can't be read, or is from a newer version, stays in the folder under another name.
        var replaced: URL?, trash = false
        func keep(_ suffix: String) throws {
            let old = aside(key,suffix)
            if link(target.path,old.path) == 0 { replaced = old }
            else if errno != ENOENT {
                let error = Self.posix()
                unlink(part.path)
                throw error
            }
        }
        switch read(target) {
        case .good(let old,_):
            if !item.exported, old.payloadSHA256 != item.header.payloadSHA256 { try keep("replaced"); trash = true }
        case .newer: try keep("newer")
        case .damaged, .missing: try keep("unreadable")
        }
        guard rename(part.path,target.path) == 0 else {
            let error = Self.posix()
            unlink(part.path)
            if let replaced { unlink(replaced.path) }
            throw error
        }
        if trash, let replaced { try? discard(replaced) }
        if !item.exported {
            let old = url(key,.exported)
            switch read(old) {
            case .good: unlink(old.path)
            case .newer: rename(old.path,aside(key,"newer").path)
            case .damaged, .missing: rename(old.path,aside(key,"unreadable").path)
            }
        }
    }

    private static func posix() -> Error { POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO) }

    /// Parts of files that a crash left. Another copy of the app may be writing, so only old ones go.
    private func removeOldParts() {
        let day = Date(timeIntervalSinceNow:-86_400)
        for name in names() where name.hasPrefix(".") && name.hasSuffix(".part") && UUID(uuidString:String(name.dropFirst().dropLast(5))) != nil {
            let part = directory.appendingPathComponent(name)
            if let date = try? FileManager.default.attributesOfItem(atPath:part.path)[.modificationDate] as? Date, date < day { unlink(part.path) }
        }
    }

    // MARK: Reading

    /// The weights that were trained from exactly these inputs. A damaged file is renamed, never deleted. One from a
    /// newer version of the app is left alone.
    public func payload(for key: String) -> Data? {
        guard Self.isKey(key[...]) else { return nil }
        return lock.withLock {
            if let item = waiting[key] { return item.payload }
            for suffix in Suffix.allCases {
                switch read(url(key,suffix)) {
                case .good(_,let payload): return payload
                case .damaged: rename(url(key,suffix).path,aside(key,"unreadable").path)
                case .missing, .newer: continue
                }
            }
            return nil
        }
    }

    /// For weights whose checksum is right but which the trainer can't read.
    public func setAside(key: String) {
        guard Self.isKey(key[...]) else { return }
        lock.withLock { for suffix in Suffix.allCases { rename(url(key,suffix).path,aside(key,"unreadable").path) } }
    }

    private func read(_ file: URL) -> Content {
        // A file that can't be opened now may be fine later, so it isn't called damaged.
        guard let data = try? Data(contentsOf:file,options:.mappedIfSafe) else { return .missing }
        switch Self.start(data) {
        case .none: return .damaged
        case .newer: return .newer
        case .header(let header,let start):
            guard file.lastPathComponent.hasPrefix(header.key), data.count-start == header.payloadBytes else { return .damaged }
            let payload = data.subdata(in:start..<data.count)
            guard Self.hex(SHA256.hash(data:payload)) == header.payloadSHA256 else { return .damaged }
            return .good(header,payload)
        }
    }

    private static func start(_ data: Data) -> Start {
        guard data.count >= 12, data.prefix(8) == magic else { return .none }
        let size = data.dropFirst(8).prefix(4).reversed().reduce(0) { $0 << 8 | Int($1) }
        guard size <= 65_536, data.count >= 12+size else { return .none }
        let head = Data(data.dropFirst(12).prefix(size))
        guard let version = try? JSONDecoder().decode(HeaderVersion.self,from:head).version else { return .none }
        guard version <= Header.current else { return .newer }
        guard let header = try? JSONDecoder().decode(Header.self,from:head) else { return .none }
        return .header(header,payload:12+size)
    }

    private func names() -> [String] { (try? FileManager.default.contentsOfDirectory(atPath:directory.path)) ?? [] }

    private func stored() -> [Entry] {
        var found = [String:Entry]()
        for name in names() {
            let parts = name.split(separator:".",omittingEmptySubsequences:false)
            guard parts.count == 2, Self.isKey(parts[0]), let suffix = Suffix(rawValue:String(parts[1])) else { continue }
            let key = String(parts[0]), file = directory.appendingPathComponent(name,isDirectory:false)
            // Both names exist only after a crash between two steps. The unexported one is the newer.
            if suffix == .exported, found[key] != nil { continue }
            guard let handle = try? FileHandle(forReadingFrom:file) else { continue }
            defer { try? handle.close() }
            guard let data = try? handle.read(upToCount:65_548), case .header(let header,_) = Self.start(data),
                  let size = try? handle.seekToEnd() else { continue }
            found[key] = Entry(key:key,name:header.name,finished:Date(timeIntervalSince1970:header.finished),seconds:header.seconds,
                               bytes:Int(size),exported:suffix == .exported,file:file)
        }
        return found.values.sorted { $0.finished < $1.finished }
    }

    private func inMemory() -> [Entry] {
        waiting.values.map { item in
            Entry(key:item.header.key,name:item.header.name,finished:Date(timeIntervalSince1970:item.header.finished),
                  seconds:item.header.seconds,bytes:item.payload.count,exported:item.exported,file:nil)
        }.sorted { $0.finished < $1.finished }
    }

    /// Every result, the oldest first.
    public var entries: [Entry] {
        lock.withLock {
            let held = inMemory(), keys = Set(held.map(\.key))
            return (held + stored().filter { !keys.contains($0.key) }).sorted { $0.finished < $1.finished }
        }
    }

    /// One result without its weights.
    public func entry(for key: String) -> Entry? { entries.first { $0.key == key } }

    // MARK: Limits

    /// Results that were not exported and are only in memory. They are lost when the app quits.
    public var unsaved: [Entry] { lock.withLock { inMemory().filter { !$0.exported } } }

    /// Why the last write failed.
    public var problem: String? { lock.withLock { waiting.values.allSatisfy(\.exported) ? nil : failure } }

    /// Call it when an export that a person chose is in its place, not for a temporary copy.
    public func markExported(_ key: String) {
        guard Self.isKey(key[...]) else { return }
        defer { post() }
        lock.withLock {
            waiting[key]?.exported = true
            rename(url(key,.trained).path,url(key,.exported).path)
            trim()
        }
    }

    private static func excess(_ entries: [Entry],_ count: Int,_ bytes: Int) -> Bool {
        entries.count > count || entries.reduce(0) { $0+$1.bytes } > bytes
    }

    /// Exported results make room by themselves, the oldest first. Nothing else is ever deleted here.
    private func trim() {
        var kept = stored()
        while Self.excess(kept,maximumCount,maximumBytes), let i = kept.firstIndex(where:\.exported) {
            if let file = kept.remove(at:i).file { unlink(file.path) }
        }
    }

    /// Results that were never exported and take more room than the limits allow, the oldest first. Enough of them to
    /// come down to three quarters, so that the question doesn't return with the next training. The newest result is
    /// never among them. Only a person decides about these.
    public func overflow() -> [Entry] {
        lock.withLock {
            var kept = stored(), extra = [Entry]()
            guard Self.excess(kept,maximumCount,maximumBytes) else { return [] }
            while kept.count > 1, Self.excess(kept,max(1,maximumCount*3/4),maximumBytes/4*3) {
                let oldest = kept.removeFirst()
                if !oldest.exported { extra.append(oldest) }
            }
            return extra
        }
    }

    public func moveToTrash(_ entries: [Entry]) throws {
        defer { post() }
        try lock.withLock {
            for entry in entries {
                guard let file = entry.file, file.deletingLastPathComponent().path == directory.path else { continue }
                try discard(file)
            }
        }
    }
}
