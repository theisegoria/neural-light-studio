// studio.project schema 1 · shared across the standalone editors.
import Foundation
import CryptoKit
import Darwin

public struct HistoryError: LocalizedError, Sendable {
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

private enum HistoryCodec {
    static func digest(_ bytes: Data) -> String {
        let hex = Array("0123456789abcdef".utf8)
        var out = [UInt8]()
        out.reserveCapacity(64)
        for byte in SHA256.hash(data:bytes) {
            out.append(hex[Int(byte >> 4)])
            out.append(hex[Int(byte & 15)])
        }
        return String(decoding:out,as:UTF8.self)
    }

    static func validHash(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys,.withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    static func object(_ data: Data) throws -> [String:Any] {
        guard let result = try JSONSerialization.jsonObject(with:visibleUTF8(data)) as? [String:Any] else {
            throw HistoryError("Expected a JSON document.")
        }
        return result
    }

    // JSONDecoder also accepts UTF-16 and UTF-32 with or without a BOM. Only
    // transcode the visible copy. Retained objects preserve every source byte.
    static func visibleUTF8(_ source: Data) throws -> Data {
        let prefix = Array(source.prefix(4))
        let encoding: String.Encoding
        if prefix == [0,0,254,255] || prefix == [255,254,0,0] { encoding = .utf32 }
        else if prefix.starts(with:[254,255]) || prefix.starts(with:[255,254]) { encoding = .utf16 }
        else if prefix.starts(with:[0,0,0]) { encoding = .utf32BigEndian }
        else if prefix.suffix(3).elementsEqual([0,0,0]) { encoding = .utf32LittleEndian }
        else if prefix.first == 0 { encoding = .utf16BigEndian }
        else if prefix.dropFirst().first == 0 { encoding = .utf16LittleEndian }
        else { return source }
        guard let string = String(data:source,encoding:encoding) else {
            throw HistoryError("Invalid document text encoding.")
        }
        return Data(string.utf8)
    }

    /// Put metadata beside existing fields without re-encoding the tool's numbers.
    static func wrap(_ source: Data, _ envelope: HistoryEnvelope) throws -> Data {
        let data = try visibleUTF8(source)
        guard let i = data.firstIndex(of:123) else { throw HistoryError("Invalid JSON document.") }
        var result = Data(data[...i])
        result.append(contentsOf:"\"suite\":".utf8)
        result.append(try encode(envelope))
        result.append(44)
        result.append(data[data.index(after:i)...])
        return result
    }

    // Long quoted strings are isolated as immutable objects. Splitting is lossless,
    // including escapes, original whitespace and non-ASCII text.
    static func chunks(_ data: Data) -> [Data] {
        if data.count < 8192 { return [data] }
        return data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to:UInt8.self)
            var start = 0, open = -1, i = 0
            var result = [Data]()
            while i < bytes.count {
                if open >= 0, bytes[i] == 92 { i += 2; continue }
                if bytes[i] == 34 {
                    if open < 0 { open = i }
                    else {
                        if i - open >= 8192 && result.count < 4094 {
                            if start < open { result.append(data.subdata(in:start..<open)) }
                            result.append(data.subdata(in:open..<(i+1)))
                            start = i+1
                        }
                        open = -1
                    }
                }
                i += 1
            }
            if start == 0 { return [data] }
            if start < data.count { result.append(data.subdata(in:start..<data.count)) }
            return result
        }
    }
}

private struct HistoryIdentity: Decodable {
    let format: String?
    let version: Int
    let suite: HistoryEnvelope?

    private enum CodingKeys: CodingKey { case format, version, suite }
    init(from decoder: Decoder) throws {
        let keys = try decoder.container(keyedBy:CodingKeys.self)
        format = try keys.decodeIfPresent(String.self,forKey:.format)
        version = try keys.decode(Int.self,forKey:.version)
        suite = keys.contains(.suite) ? try keys.decode(HistoryEnvelope.self,forKey:.suite) : nil
    }
}

private struct HistoryState: Codable, Sendable, Equatable {
    let sha256: String
    let bytes: Int
    let parts: [String]
    var references: [HistoryReference]

    init(_ data: Data, references: [HistoryReference], store: inout [String:Data]) {
        sha256 = HistoryCodec.digest(data)
        bytes = data.count
        self.references = references
        let chunks = HistoryCodec.chunks(data)
        var keys = [String]()
        for chunk in chunks {
            let key = chunks.count == 1 ? sha256 : HistoryCodec.digest(chunk)
            if store[key] == nil { store[key] = chunk }
            keys.append(key)
        }
        parts = keys
    }

    func read(_ store:[String:Data]) throws -> Data {
        guard bytes > 0, bytes <= HistoryTimeline.maximumBudget,
              !parts.isEmpty, parts.count <= 4096 else { throw HistoryError("Invalid snapshot descriptor.") }
        var data = Data()
        for key in parts {
            guard let chunk = store[key], chunk.count <= bytes-data.count else {
                throw HistoryError("Missing or inconsistent stored data.")
            }
            if parts.count == 1 { data = chunk } else { data.append(chunk) }
        }
        guard data.count == bytes, HistoryCodec.digest(data) == sha256 else { throw HistoryError("Snapshot SHA-256 mismatch.") }
        return data
    }

    func validate(_ objects:[String:Data], format:String?) throws {
        let payload = try read(objects)
        let doc = try JSONDecoder().decode(HistoryIdentity.self,from:HistoryCodec.visibleUTF8(payload))
        guard doc.suite == nil, doc.format == format, doc.version > 0, references.count <= 256,
              Set(references.map(\.role)).count == references.count else { throw HistoryError("Invalid historical state.") }
        for ref in references { try ref.validate() }
    }
}

public struct HistoryStep: Codable, Sendable, Equatable {
    public let seq: Int
    public let op: String
    public let params: [String:String]
    fileprivate let before: HistoryState
    fileprivate let after: HistoryState

    public var beforeHash: String { before.sha256 }
    public var afterHash: String { after.sha256 }

    fileprivate func validate() throws {
        guard seq > 0, !op.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty, op.utf8.count <= 512,
              !op.unicodeScalars.contains(where:{ $0.value < 32 }), params.count <= 128,
              params.allSatisfy({ !$0.key.isEmpty && $0.key.utf8.count <= 128 && $0.value.utf8.count <= 4096 }),
              before != after else { throw HistoryError("Invalid history operation.") }
    }
}

private struct HistoryHead: Codable, Sendable {
    let original: HistoryState
    let base: HistoryState
    let cursor: Int
    let stepCount: Int
    let highWater: Int
    let budget: Int
    let journalSHA256: String
    let lineHashes: [String]
    let activeSHA256: String
}

private struct HistoryStorage: Codable, Sendable {
    let head: HistoryHead
    let journal: String
    let objects: [String:Data]
}

private struct HistoryEnvelope: Codable, Sendable {
    let format: String
    let schemaVersion: Int
    let projectId: UUID
    let tool: String
    let toolFormatVersion: Int
    let createdWith: String
    let references: [HistoryReference]
    let history: HistoryStorage?
}

public struct HistoryTimeline: Sendable, Equatable {
    public static let maximumBudget = 2_147_483_648
    public private(set) var projectId: UUID
    public private(set) var tool: String
    public private(set) var createdWith: String
    public private(set) var enrolled: Bool
    public private(set) var steps: [HistoryStep]
    public private(set) var cursor: Int
    public private(set) var budget: Int
    public private(set) var warnings: [String]
    public private(set) var current: Data
    private var objects: [String:Data]
    private var original: HistoryState
    private var base: HistoryState
    private var highWater: Int
    private var format: String?

    private var active: HistoryState { cursor == 0 ? base : steps[cursor-1].after }
    public var references: [HistoryReference] { active.references }
    public var undoName: String? { cursor > 0 ? steps[cursor-1].op : nil }
    public var redoName: String? { cursor < steps.count ? steps[cursor].op : nil }
    public var storedBytes: Int { objects.values.reduce(0) { $0 + $1.count } }
    public func originalData() throws -> Data { try original.read(objects) }

    // Plain documents and individual undo states decode in one pass. A top-level
    // suite key (even null) must go through the same history checks as the editor.
    private struct DocumentInput<State: Decodable>: Decodable {
        private enum Keys: CodingKey { case suite }
        let plain: State?

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Keys.self)
            plain = fields.contains(.suite) ? nil : try State(from: decoder)
        }
    }

    static func decodeDocument<State: Decodable>(_ type: State.Type, from data: Data, tool: String) throws -> State {
        let decoder = JSONDecoder()
        let visible = try HistoryCodec.visibleUTF8(data)
        if let plain = try decoder.decode(DocumentInput<State>.self, from: visible).plain {
            return plain
        }
        let current = try HistoryTimeline(data: visible, tool: tool).current
        return try decoder.decode(type, from: HistoryCodec.visibleUTF8(current))
    }

    public init(data: Data, tool: String) throws {
        try self.init(data:data,tool:tool,external:nil)
    }

    private init(data:Data,tool:String,external:HistoryStorage?) throws {
        let decoder = JSONDecoder()
        let identity = try decoder.decode(HistoryIdentity.self,from:HistoryCodec.visibleUTF8(data))
        guard identity.version > 0, !tool.isEmpty, tool.utf8.count <= 128 else { throw HistoryError("Invalid document version or tool.") }
        self.tool = tool
        format = identity.format
        warnings = []
        if let meta = identity.suite {
            guard meta.format == "studio.project", meta.schemaVersion == 1, meta.tool == tool,
                  meta.toolFormatVersion == identity.version, !meta.createdWith.isEmpty,
                  (meta.history == nil) != (external == nil), let storage = external ?? meta.history else {
                throw HistoryError("Wrong tool, unsupported version or missing history. Use the original editor or pack the archive.")
            }
            let h = storage.head
            guard (0...100_000).contains(h.stepCount), h.lineHashes.count == h.stepCount, (0...h.stepCount).contains(h.cursor),
                  (1...Self.maximumBudget).contains(h.budget), h.highWater >= h.stepCount,
                  HistoryCodec.validHash(h.journalSHA256), HistoryCodec.validHash(h.activeSHA256)
            else { throw HistoryError("Invalid history head.") }
            enrolled = true
            projectId = meta.projectId
            createdWith = meta.createdWith
            budget = h.budget
            highWater = h.highWater
            original = h.original
            base = h.base
            objects = storage.objects
            let journal = Data(storage.journal.utf8)
            let torn = !journal.isEmpty && journal.last != 10
            // Only the separate JSONL file is recoverable. An inline journal
            // shares an atomic save with visible content. Never let autosave
            // overwrite a damaged document with an older recovered cursor.
            guard !torn || external != nil else {
                throw HistoryError("Incomplete inline journal. Preserve the original and restore a known good copy.")
            }
            let complete = torn ? Data(journal.prefix((journal.lastIndex(of:10) ?? -1)+1)) : journal
            if !torn && HistoryCodec.digest(complete) != h.journalSHA256 {
                throw HistoryError("History journal SHA-256 mismatch.")
            }
            let lines = complete.split(separator:10,omittingEmptySubsequences:true)
            guard lines.count <= h.lineHashes.count else { throw HistoryError("Unexpected journal records.") }
            steps = try lines.enumerated().map { index,line in
                let bytes = Data(line)
                guard HistoryCodec.digest(bytes) == h.lineHashes[index] else { throw HistoryError("Damaged history entry.") }
                return try decoder.decode(HistoryStep.self,from:bytes)
            }
            guard steps.count == h.stepCount - (torn ? 1 : 0) else { throw HistoryError("Missing history records.") }
            cursor = min(h.cursor,steps.count)
            current = Data()
            let prior = try active.read(objects)
            current = prior
            try verify()
            if torn {
                warnings.append("Ignored an incomplete final journal entry. Verify the recovered state before saving.")
                discardUnused()
            } else {
                guard active.sha256 == h.activeSHA256, meta.references == active.references else {
                    throw HistoryError("History head is out of sync.")
                }
                var visible = try HistoryCodec.object(data)
                visible.removeValue(forKey:"suite")
                let authored = try HistoryCodec.object(current)
                guard (visible as NSDictionary).isEqual(to:authored) else {
                    throw HistoryError("Document content differs from the active history step. Preserve the file and resolve the conflict.")
                }
            }
        } else {
            guard external == nil, data.count <= Self.maximumBudget else { throw HistoryError("Missing envelope or oversized document.") }
            var initial = [String:Data]()
            let state = HistoryState(Data(data),references:[],store:&initial)
            current = Data(data)
            objects = initial
            base = state
            original = state
            budget = Self.maximumBudget
            highWater = 0
            steps = []
            cursor = 0
            projectId = UUID()
            createdWith = Studio.version
            enrolled = false
        }
    }

    public mutating func enable() { enrolled = true }

    public mutating func record(_ data: Data, op: String, params: [String:String] = [:]) throws {
        if current == data { return }
        let id = try JSONDecoder().decode(HistoryIdentity.self,from:HistoryCodec.visibleUTF8(data))
        guard id.suite == nil, id.version > 0, id.format == format else {
            throw HistoryError("Record only the inner document for this tool.")
        }
        guard data.count <= budget else { throw HistoryError("Increase the history budget to fit this document.") }
        var next = self
        let after = HistoryState(Data(data),references:references,store:&next.objects)
        try next.append(after,bytes:data,op:op,params:params)
        self = next
    }

    public mutating func link(_ reference:HistoryReference) throws {
        try reference.validate()
        var after = active
        let existing = after.references.firstIndex { $0.role == reference.role }
        if let existing { after.references[existing] = reference }
        else { after.references.append(reference) }
        guard after.references.count <= 256 else { throw HistoryError("Too many linked files.") }
        if after == active { return }
        var next = self
        try next.append(after,bytes:current,op:existing == nil ? "Link Asset" : "Relink Asset",
                        params:["role":reference.role,"kind":reference.kind])
        self = next
    }

    public mutating func unlink(role:String) throws {
        var after = active
        after.references.removeAll { $0.role == role }
        guard after != active else { throw HistoryError("Unknown reference role.") }
        var next = self
        try next.append(after,bytes:current,op:"Unlink Asset",params:["role":role])
        self = next
    }

    private mutating func append(_ state:HistoryState, bytes:Data, op:String, params:[String:String]) throws {
        guard highWater < Int.max, cursor < 100_000 else { throw HistoryError("History is full. Save a clean copy to continue.") }
        let step = HistoryStep(seq:highWater+1,op:op,params:params,before:active,after:state)
        try step.validate()
        let branching = cursor < steps.count
        if branching { steps.removeLast(steps.count-cursor) }
        steps.append(step)
        current = bytes
        cursor += 1
        highWater += 1
        if branching { discardUnused() }
        try prune()
    }

    private mutating func discardUnused() {
        var keep = Set(original.parts)
        keep.formUnion(base.parts)
        for step in steps { keep.formUnion(step.after.parts) }
        objects = objects.filter { keep.contains($0.key) }
    }

    private mutating func prune() throws {
        var size = storedBytes
        guard size > budget else { return }
        var refs = [String:Int]()
        for key in original.parts + base.parts { refs[key,default:0] += 1 }
        for step in steps { for key in step.after.parts { refs[key,default:0] += 1 } }
        func release(_ parts:[String]) {
            for key in parts {
                refs[key,default:0] -= 1
                if refs[key] == 0 { size -= objects.removeValue(forKey:key)?.count ?? 0 }
            }
        }
        var skip = 0
        while size > budget && skip < cursor {
            release(base.parts)
            base = steps[skip].after
            skip += 1
        }
        if skip > 0 { steps.removeFirst(skip); cursor -= skip }
        while size > budget && cursor < steps.count {
            let dropped = steps.removeLast()
            release(dropped.after.parts)
        }
        guard size <= budget else {
            throw HistoryError("Increase the budget to keep both the original and current document.")
        }
    }

    public mutating func setBudget(_ bytes:Int) throws {
        guard (1...Self.maximumBudget).contains(bytes) else { throw HistoryError("Choose a history budget from 1 byte to 2 GiB.") }
        var next = self
        next.budget = bytes
        try next.prune()
        self = next
    }

    public mutating func undo() throws {
        guard cursor > 0 else { throw HistoryError("Already at the oldest retained step.") }
        current = try steps[cursor-1].before.read(objects)
        cursor -= 1
    }

    public mutating func redo() throws {
        guard cursor < steps.count else { throw HistoryError("No later step to restore.") }
        current = try steps[cursor].after.read(objects)
        cursor += 1
    }

    public func verify() throws {
        guard (0...steps.count).contains(cursor), storedBytes <= budget,
              highWater >= (steps.last?.seq ?? 0) else { throw HistoryError("Invalid history head or storage budget.") }
        for (key,bytes) in objects {
            guard HistoryCodec.validHash(key), HistoryCodec.digest(bytes) == key else {
                throw HistoryError("Stored object SHA-256 mismatch.")
            }
        }
        try original.validate(objects,format:format)
        if base != original { try base.validate(objects,format:format) }
        var expected = base, number = 0
        for step in steps {
            guard step.seq > number, step.before == expected else { throw HistoryError("History chain is not contiguous.") }
            try step.validate()
            try step.after.validate(objects,format:format)
            expected = step.after
            number = step.seq
        }
        guard try active.read(objects) == current else { throw HistoryError("History cursor disagrees with the project.") }
    }

    public func verifyPayloads(_ validate: (Data) throws -> Void) throws {
        try verify()
        try validate(original.read(objects))
        if base.sha256 != original.sha256 { try validate(base.read(objects)) }
        for step in steps where step.before.sha256 != step.after.sha256 {
            try validate(step.after.read(objects))
        }
    }

    private func storage() throws -> HistoryStorage {
        var journal = Data(), hashes = [String]()
        for step in steps {
            let line = try HistoryCodec.encode(step)
            hashes.append(HistoryCodec.digest(line))
            journal.append(line)
            journal.append(10)
        }
        let head = HistoryHead(original:original,base:base,cursor:cursor,stepCount:steps.count,
                               highWater:highWater,budget:budget,journalSHA256:HistoryCodec.digest(journal),
                               lineHashes:hashes,activeSHA256:active.sha256)
        return HistoryStorage(head:head,journal:String(decoding:journal,as:UTF8.self),objects:objects)
    }

    private func envelope(_ history:HistoryStorage?) throws -> HistoryEnvelope {
        let identity = try JSONDecoder().decode(HistoryIdentity.self,from:HistoryCodec.visibleUTF8(current))
        return HistoryEnvelope(format:"studio.project",schemaVersion:1,projectId:projectId,tool:tool,
                               toolFormatVersion:identity.version,createdWith:createdWith,
                               references:references,history:history)
    }

    public func encoded() throws -> Data {
        guard enrolled else { return current }
        let bytes = try HistoryCodec.wrap(current,envelope(storage()))
        guard bytes.count <= Self.maximumFileBytes else {
            throw HistoryError("The encoded document is too large. Reduce the history budget before saving.")
        }
        return bytes
    }

    public func unpack(to destination: URL) throws {
        guard enrolled else { throw HistoryError("Enable history before unpacking.") }
        try verify()
        let fm = FileManager.default
        let parent = destination.deletingLastPathComponent()
        let scratch = parent.appendingPathComponent(".studio-unpack-"+UUID().uuidString)
        let history = scratch.appendingPathComponent("history")
        let members = history.appendingPathComponent("objects")
        try fm.createDirectory(at:scratch,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        defer { try? fm.removeItem(at:scratch) }
        try fm.createDirectory(at:members,withIntermediateDirectories:true)
        let archive = try storage()
        try HistoryCodec.wrap(current,envelope(nil)).write(to:scratch.appendingPathComponent("project.json"))
        try HistoryCodec.encode(archive.head).write(to:history.appendingPathComponent("head.json"))
        try Data(archive.journal.utf8).write(to:history.appendingPathComponent("journal.jsonl"))
        for (key,bytes) in archive.objects {
            try bytes.write(to:members.appendingPathComponent(key),options:.withoutOverwriting)
        }
        guard renamex_np(scratch.path,destination.path,UInt32(RENAME_EXCL)) == 0 else {
            throw HistoryError("Choose a new folder for the unpacked project.")
        }
    }

    public static func loadArchive(_ directory:URL,tool:String) throws -> HistoryTimeline {
        let history = directory.appendingPathComponent("history")
        let members = history.appendingPathComponent("objects")
        for dir in [directory,history,members] {
            var info = stat()
            guard lstat(dir.path,&info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
                throw HistoryError("Missing archive folder or unsafe directory link.")
            }
        }
        let data = try file(directory.appendingPathComponent("project.json"))
        let head = try JSONDecoder().decode(HistoryHead.self,from:file(history.appendingPathComponent("head.json")))
        let lines = try file(history.appendingPathComponent("journal.jsonl"))
        // A crash can split a multi-byte character in the unfinished record.
        // Preserve every complete line verbatim for the hash checks above.
        let journal: String
        if let text = String(data:lines,encoding:.utf8) {
            journal = text
        } else if lines.last != 10,
                  let text = String(data:lines.prefix((lines.lastIndex(of:10) ?? -1)+1),encoding:.utf8) {
            journal = text + "\u{fffd}"
        } else {
            throw HistoryError("Invalid journal text.")
        }
        let keys = try FileManager.default.contentsOfDirectory(atPath:members.path)
        guard keys.count <= 1_000_000 else { throw HistoryError("Too many objects.") }
        var objects = [String:Data](), total = 0
        for key in keys {
            guard HistoryCodec.validHash(key) else { throw HistoryError("Invalid stored object name.") }
            let bytes = try file(members.appendingPathComponent(key))
            total += bytes.count
            guard total <= Self.maximumBudget else { throw HistoryError("History data exceeds its limit.") }
            objects[key] = bytes
        }
        return try HistoryTimeline(data:data,tool:tool,external:HistoryStorage(head:head,journal:journal,objects:objects))
    }

    private static let maximumFileBytes = 4_294_967_296

    static func file(_ url:URL) throws -> Data {
        let fd = open(url.path,O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw HistoryError("Cannot read \(url.lastPathComponent).") }
        let handle = FileHandle(fileDescriptor:fd,closeOnDealloc:false)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd,&info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= maximumFileBytes else {
            throw HistoryError("Choose a regular document file within the size limit.")
        }
        let data = try handle.readToEnd() ?? Data()
        guard data.count == info.st_size else { throw HistoryError("Document changed while reading.") }
        return data
    }
}
