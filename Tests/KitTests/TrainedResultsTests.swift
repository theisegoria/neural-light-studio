import Foundation
import Testing
@testable import StudioKit

// This file is the same in every studio that trains. It works in temporary folders and never sets
// `TrainedResults.current`, which other tests would see.

private final class Bin: @unchecked Sendable {
    private let lock = NSLock()
    private var items = [String]()
    var names: [String] { lock.withLock { items } }
    func take(_ url: URL) throws {
        try FileManager.default.removeItem(at:url)
        lock.withLock { items.append(url.lastPathComponent) }
    }
}

private struct Shelf {
    let root: URL
    let bin = Bin()
    var folder: URL { root.appendingPathComponent("Trained Results") }
    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("trained-results-" + UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
    }
    func open(count: Int = 100, bytes: Int = 1 << 30) -> TrainedResults {
        TrainedResults(directory:folder,maximumCount:count,maximumBytes:bytes,discard:bin.take)
    }
    var files: [String] { ((try? FileManager.default.contentsOfDirectory(atPath:folder.path)) ?? []).sorted() }
    func remove() { try? FileManager.default.removeItem(at:root) }
}

private func key(_ text: String) -> String { TrainedResults.key("test",[Data(text.utf8)]) }
private func day(_ n: Int) -> Date { Date(timeIntervalSince1970:Double(n)*86_400) }

@Test func trainedResultComesBackAfterARestart() throws {
    let shelf = try Shelf()
    defer { shelf.remove() }
    let bytes = Data((0..<10_000).map { UInt8(truncatingIfNeeded:$0*7) })
    #expect(shelf.files.isEmpty)
    #expect(shelf.open().store(bytes,key:key("a"),name:"Arm",seconds:12,finished:day(1)))
    #expect(shelf.files == [key("a") + ".trained"])
    let next = shelf.open()
    #expect(next.payload(for:key("a")) == bytes)
    #expect(next.payload(for:key("b")) == nil)
    let entry = try #require(next.entry(for:key("a")))
    #expect(entry.name == "Arm" && entry.seconds == 12 && entry.finished == day(1) && !entry.exported)
}

@Test func trainingKeysKeepTheirPartsApart() {
    let a = Data("a".utf8), b = Data("b".utf8), ab = Data("ab".utf8)
    #expect(TrainedResults.key("t",[a,b]) != TrainedResults.key("t",[ab,Data()]))
    #expect(TrainedResults.key("t",[a,b]) != TrainedResults.key("t",[b,a]))
    #expect(TrainedResults.key("t",[a]) != TrainedResults.key("u",[a]))
    #expect(TrainedResults.key("t",[a]) == TrainedResults.key("t",[a]))
}

@Test func unwritableResultStaysInMemoryUntilItCanBeSaved() throws {
    let shelf = try Shelf()
    defer { shelf.remove() }
    // A file where the folder belongs.
    try Data().write(to:shelf.folder)
    let results = shelf.open(), bytes = Data("weights".utf8)
    #expect(!results.store(bytes,key:key("a"),name:"Arm",seconds:1))
    #expect(results.payload(for:key("a")) == bytes)
    #expect(results.unsaved.map(\.name) == ["Arm"] && results.problem != nil)
    #expect(!results.saveUnsaved())
    try FileManager.default.removeItem(at:shelf.folder)
    #expect(results.saveUnsaved())
    #expect(results.unsaved.isEmpty && results.problem == nil)
    #expect(shelf.open().payload(for:key("a")) == bytes)
}

@Test func damagedResultIsSetAsideAndNewerOneLeftAlone() throws {
    let shelf = try Shelf()
    defer { shelf.remove() }
    let results = shelf.open(), file = shelf.folder.appendingPathComponent(key("a") + ".trained")
    results.store(Data("weights".utf8),key:key("a"),name:"Arm",seconds:1)
    var bytes = try Data(contentsOf:file)
    bytes[bytes.count-1] ^= 1
    try bytes.write(to:file)
    #expect(results.payload(for:key("a")) == nil)
    #expect(shelf.files.count == 1 && shelf.files[0].hasSuffix(".unreadable"))

    let head = Data(#"{"version":99}"#.utf8), newer = shelf.folder.appendingPathComponent(key("b") + ".trained")
    var size = UInt32(head.count).littleEndian
    try (Data("STUDIOTR".utf8) + Data(bytes:&size,count:4) + head).write(to:newer)
    #expect(results.payload(for:key("b")) == nil)
    #expect(FileManager.default.fileExists(atPath:newer.path))
}

@Test(arguments:["trained","exported"]) func trainingAgainNeverDiscardsAFileItCannotRead(_ suffix: String) throws {
    let shelf = try Shelf()
    defer { shelf.remove() }
    let head = Data(#"{"version":99}"#.utf8)
    var size = UInt32(head.count).littleEndian
    let newer = Data("STUDIOTR".utf8) + Data(bytes:&size,count:4) + head, results = shelf.open()
    try FileManager.default.createDirectory(at:shelf.folder,withIntermediateDirectories:false)
    for (name,bytes,ending) in [("newer",newer,".newer"),("damaged",Data("?".utf8),".unreadable")] {
        try bytes.write(to:shelf.folder.appendingPathComponent(key(name) + "." + suffix))
        #expect(results.store(Data([1]),key:key(name),name:name,seconds:1))
        #expect(results.payload(for:key(name)) == Data([1]))
        let aside = try #require(shelf.files.first { $0.hasPrefix(key(name)) && $0.hasSuffix(ending) })
        #expect(try Data(contentsOf:shelf.folder.appendingPathComponent(aside)) == bytes)
    }
    #expect(shelf.bin.names.isEmpty && shelf.files.count == 4)
}

@Test func exportedResultsMakeRoomAndOthersNeedAnAnswer() throws {
    let shelf = try Shelf()
    defer { shelf.remove() }
    let results = shelf.open(count:4)
    for n in 1...4 { results.store(Data([UInt8(n)]),key:key("\(n)"),name:"\(n)",seconds:1,finished:day(n)) }
    results.markExported(key("2"))
    results.store(Data([5]),key:key("5"),name:"5",seconds:1,finished:day(5))
    #expect(results.entries.map(\.name) == ["1","3","4","5"])
    #expect(results.overflow().isEmpty && shelf.bin.names.isEmpty)

    results.store(Data([6]),key:key("6"),name:"6",seconds:1,finished:day(6))
    #expect(results.entries.count == 5)
    let extra = results.overflow()
    #expect(extra.map(\.name) == ["1","3"])
    try results.moveToTrash(extra)
    #expect(results.entries.map(\.name) == ["4","5","6"])
    #expect(shelf.bin.names.count == 2 && results.overflow().isEmpty)
}

@Test func newestResultIsNeverOffered() throws {
    let shelf = try Shelf()
    defer { shelf.remove() }
    let results = shelf.open(bytes:10)
    results.store(Data(count:100),key:key("1"),name:"1",seconds:1,finished:day(1))
    #expect(results.overflow().isEmpty)
    results.store(Data(count:100),key:key("2"),name:"2",seconds:1,finished:day(2))
    #expect(results.overflow().map(\.name) == ["1"])
}

@Test func otherWeightsForTheSameInputsGoToTheTrash() throws {
    let shelf = try Shelf()
    defer { shelf.remove() }
    let results = shelf.open()
    results.store(Data([1]),key:key("a"),name:"A",seconds:1)
    results.store(Data([1]),key:key("a"),name:"A",seconds:1)
    #expect(shelf.bin.names.isEmpty)
    results.store(Data([2]),key:key("a"),name:"A",seconds:1)
    #expect(shelf.bin.names.count == 1 && results.payload(for:key("a")) == Data([2]))
    results.markExported(key("a"))
    // The same weights again are still exported. Other weights are not.
    results.store(Data([2]),key:key("a"),name:"A",seconds:1)
    #expect(results.entries.map(\.exported) == [true])
    results.store(Data([3]),key:key("a"),name:"A",seconds:1)
    #expect(results.entries.map(\.exported) == [false] && results.payload(for:key("a")) == Data([3]))
}
