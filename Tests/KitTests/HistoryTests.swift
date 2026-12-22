import Foundation
import Testing
#if STUDIO_SUITE
@testable import StudioHistory
#else
@testable import StudioKit
#endif

private func historyFixture(_ i:Int, blob:String = "") -> Data {
    Data(("  {\"format\":\"fixture\",\"version\":1,\"long\":\""+blob+"\",\"step\":"+String(i)+"}\n").utf8)
}

private func temporaryHistoryFolder() throws -> URL {
    let f = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:f,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
    return f
}

@Test func persistentHistoryRoundTripAndBranch() throws {
    let initial = historyFixture(0)
    var timeline = try HistoryTimeline(data:initial,tool:"terrain-studio")
    #expect(!timeline.enrolled)
    #expect(try timeline.encoded() == initial)
    try timeline.record(historyFixture(1),op:"Brush Stroke",params:["kind":"raise"])
    #expect(try timeline.encoded() == historyFixture(1))
    timeline.enable()
    try timeline.record(historyFixture(2),op:"Water")
    try timeline.undo()
    let bytes = try timeline.encoded()
    let reopened = try HistoryTimeline(data:bytes,tool:"terrain-studio")
    #expect(reopened == timeline)
    #expect(reopened.undoName == "Brush Stroke" && reopened.redoName == "Water")
    #expect(try reopened.encoded() == bytes)
    #expect(throws:HistoryError.self) { try HistoryTimeline(data:bytes,tool:"other") }
    var branch = reopened
    try branch.record(historyFixture(3),op:"Scatter")
    #expect(branch.steps.map(\.seq) == [1,3] && branch.redoName == nil)
    #expect(throws:HistoryError.self) { try branch.redo() }
    try branch.undo()
    try branch.undo()
    #expect(branch.current == initial)
    #expect(try branch.originalData() == initial)
    #expect(throws:HistoryError.self) { try branch.undo() }
    #expect(throws:HistoryError.self) { try branch.record(bytes,op:"Recursive") }
    #expect(throws:HistoryError.self) { try branch.record(historyFixture(1),op:"\n") }
    try branch.verify()
}

@Test func persistentHistoryKeepsTheVersionThatCreatedIt() throws {
    var timeline = try HistoryTimeline(data:historyFixture(0),tool:"terrain-studio")
    #expect(timeline.createdWith == Studio.version)
    timeline.enable()
    try timeline.record(historyFixture(1),op:"Brush Stroke")
    let current = Data("\"createdWith\":\"\(Studio.version)\"".utf8)
    var older = try timeline.encoded()
    let place = try #require(older.range(of:current))
    older.replaceSubrange(place,with:Data(#""createdWith":"0.0.9""#.utf8))
    var reopened = try HistoryTimeline(data:older,tool:"terrain-studio")
    try reopened.record(historyFixture(2),op:"Water")
    #expect(try HistoryTimeline(data:reopened.encoded(),tool:"terrain-studio").createdWith == "0.0.9")
}

@Test func persistentHistoryPreservesLegacyTextEncodings() throws {
    let text = #"  {"version":1,"name":"水 💧","decimal":0.3333333333333333}"#
    for encoding: String.Encoding in [.utf8,.utf16,.utf16BigEndian,.utf16LittleEndian,.utf32,.utf32BigEndian,.utf32LittleEndian] {
        let original = try #require(text.data(using:encoding))
        var history = try HistoryTimeline(data:original,tool:"test")
        history.enable()
        let encoded = try history.encoded()
        #expect(String(data:encoded,encoding:.utf8)?.contains("0.3333333333333333") == true)
        let reopened = try HistoryTimeline(data:encoded,tool:"test")
        #expect(reopened.current == original)
        #expect(try reopened.originalData() == original)
    }
    let invalid = Data(#"{"suite":null,"version":1}"#.utf8)
    #expect(throws:DecodingError.self) { try HistoryTimeline(data:invalid,tool:"test") }
}

@Test func persistentHistoryPruningAndLargeInputs() throws {
    let blob = String(repeating:"AbCdE9",count:4096)
    let source = historyFixture(0,blob:blob)
    var t = try HistoryTimeline(data:source,tool:"test")
    t.enable()
    for i in 1...12 { try t.record(historyFixture(i,blob:blob),op:"Input") }
    #expect(t.storedBytes < source.count+1024)
    let before = t
    #expect(throws:HistoryError.self) { try t.setBudget(10) }
    #expect(before == t)
    let limit = source.count + 52
    try t.setBudget(limit)
    #expect(t.steps.count < 12 && !t.steps.isEmpty && t.storedBytes <= limit)
    let retained = t.steps.count
    while t.undoName != nil { try t.undo() }
    #expect(t.current == historyFixture(12-retained,blob:blob))
    #expect(try t.originalData() == source)
    let reloaded = try HistoryTimeline(data:t.encoded(),tool:"test")
    #expect(t == reloaded)
    while t.redoName != nil { try t.redo() }
    #expect(t.current == historyFixture(12,blob:blob))
    try t.verify()
}

@Test func persistentHistoryArchiveRecoveryAndIntegrity() throws {
    let root = try temporaryHistoryFolder()
    defer { try? FileManager.default.removeItem(at:root) }
    let dir = root.appendingPathComponent("bundle")
    let journal = dir.appendingPathComponent("history/journal.jsonl")
    var t = try HistoryTimeline(data:historyFixture(0),tool:"test")
    t.enable()
    try t.record(historyFixture(1),op:"Import")
    try t.record(historyFixture(2),op:"Erode")
    try t.unpack(to:dir)
    #expect(throws:HistoryError.self) { try t.unpack(to:dir) }
    #expect(try HistoryTimeline.loadArchive(dir,tool:"test") == t)
    let data = try Data(contentsOf:journal)
    try Data(data.dropLast(19)).write(to:journal)
    let repaired = try HistoryTimeline.loadArchive(dir,tool:"test")
    #expect(repaired.warnings.count == 1 && repaired.cursor == 1 && repaired.steps.count == 1)
    #expect(repaired.current == historyFixture(1))
    let prefix = Data(data.prefix(through:try #require(data.firstIndex(of:10))))
    try (prefix + Data([123,34,0xe6,0x9d])).write(to:journal)
    #expect(try HistoryTimeline.loadArchive(dir,tool:"test") == repaired)
    try (prefix + Data([123,34,0xe6,0x9d,10])).write(to:journal)
    #expect(throws:HistoryError.self) { try HistoryTimeline.loadArchive(dir,tool:"test") }
    let saved = try HistoryTimeline(data:repaired.encoded(),tool:"test")
    #expect(saved.warnings.isEmpty)
    try Data(String(decoding:data,as:UTF8.self).replacingOccurrences(of:"Import",with:"Tamper").utf8).write(to:journal)
    #expect(throws:HistoryError.self) { try HistoryTimeline.loadArchive(dir,tool:"test") }
    try data.write(to:journal)
    let f = dir.appendingPathComponent("history/objects/"+t.steps[0].beforeHash)
    try Data("bad".utf8).write(to:f)
    #expect(throws:HistoryError.self) { try HistoryTimeline.loadArchive(dir,tool:"test") }
    let changed = String(decoding:try t.encoded(),as:UTF8.self).replacingOccurrences(of:"\"step\":2",with:"\"step\":7")
    #expect(throws:HistoryError.self) { try HistoryTimeline(data:Data(changed.utf8),tool:"test") }
    var inline = try #require(try JSONSerialization.jsonObject(with:t.encoded()) as? [String:Any])
    var suite = try #require(inline["suite"] as? [String:Any])
    var storage = try #require(suite["history"] as? [String:Any])
    storage["journal"] = String(decoding:data.dropLast(19),as:UTF8.self)
    suite["history"] = storage
    inline["suite"] = suite
    let damaged = try JSONSerialization.data(withJSONObject:inline)
    #expect(throws:HistoryError.self) { try HistoryTimeline(data:damaged,tool:"test") }
}

@Test func persistentHistoryReversibleReferences() throws {
    let root = try temporaryHistoryFolder()
    defer { try? FileManager.default.removeItem(at:root) }
    let project = root.appendingPathComponent("test.project")
    let file = root.appendingPathComponent("clip.bvh")
    let bytes = historyFixture(1)
    try bytes.write(to:project)
    try Data("first".utf8).write(to:file)
    var h = try HistoryTimeline(data:bytes,tool:"motion")
    h.enable()
    let ref = try HistoryReference.make(file:file,relativeTo:project,kind:"motion",role:"source")
    try h.link(ref)
    #expect(h.references == [ref])
    try Data("second".utf8).write(to:file)
    #expect(ref.status(relativeTo:project) == "changed")
    let revised = try ref.relink(file:file,relativeTo:project)
    try h.link(revised)
    try h.undo()
    #expect(h.references == [ref])
    let restored = try HistoryTimeline(data:h.encoded(),tool:"motion")
    #expect(restored.references == [ref])
    try h.redo()
    #expect(h.references == [revised])
    try h.unlink(role:"source")
    #expect(h.references.isEmpty)
    #expect(try Data(contentsOf:file) == Data("second".utf8))
    try h.verify()
}

@Test func persistentHistoryRandomModelReplay() throws {
    let rounds = ProcessInfo.processInfo.environment["STUDIO_HISTORY_LONG"] == "1" ? 1_000 : 4
    var rng:UInt64 = 42617
    for round in 0..<rounds {
        var t = try HistoryTimeline(data:historyFixture(round),tool:"test")
        t.enable()
        var expected = [t.current]
        for i in 0..<50 {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            let bytes = historyFixture(Int(rng >> 2))
            try t.record(bytes,op:"Change \(i%5)")
            expected.append(bytes)
        }
        t = try HistoryTimeline(data:t.encoded(),tool:"test")
        for i in (0..<50).reversed() {
            try t.undo()
            guard expected[i] == t.current else { throw HistoryError("Wrong undo in trial \(round).") }
        }
        t = try HistoryTimeline(data:t.encoded(),tool:"test")
        for i in 1...50 {
            try t.redo()
            guard expected[i] == t.current else { throw HistoryError("Wrong redo in trial \(round).") }
        }
    }
}

@Test func historyErrorsKeepNumbersPlain() {
    #expect(HistoryError("Revision \(12345) of \(UInt64(9876543)).").errorDescription == "Revision 12345 of 9876543.")
}
