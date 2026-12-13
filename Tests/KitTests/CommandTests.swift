import Foundation
import Testing
#if STUDIO_SUITE
@testable import StudioHistory
#else
@testable import StudioKit
#endif

private struct CommandFixture {
    let directory: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("cli-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false)
    }

    func item(_ name: String) -> URL { directory.appendingPathComponent(name) }

    @discardableResult
    func run(_ cmd: String, _ rest: String...) throws -> String {
        try HistoryCommand.run([cmd] + rest,tool:"tests",extensions:["fixture"]) { data,_ in
            guard let object = try JSONSerialization.jsonObject(with:data) as? [String:Any],
                  object["value"] as? Int != nil else {
                throw HistoryError("Missing value.")
            }
        }
    }
}

@Test func historyCommandProtectsInputsAndVerifiesOlderStates() throws {
    let f = try CommandFixture()
    defer { try? FileManager.default.removeItem(at:f.directory) }
    let initial = f.item("Valid.fixture")
    let raw = Data(#"{"version":1,"value":20}"#.utf8)
    try raw.write(to:initial)
    let bad = f.item("Bad.fixture")
    let invalid = Data(#"{"version":1,"other":20}"#.utf8)
    var archive = try HistoryTimeline(data:invalid,tool:"tests")
    archive.enable()
    try archive.record(raw,op:"Current looks valid")
    try archive.encoded().write(to:bad)
    #expect(throws:HistoryError.self) { try f.run("verify",bad.path) }
    #expect(throws:HistoryError.self) { try f.run("init",initial.path,"--out",bad.path) }
    #expect(throws:HistoryError.self) { try f.run("init",initial.path,"--out",f.item("Wrong.txt").path) }
    let alias = f.item("Other.fixture")
    try FileManager.default.linkItem(at:initial,to:alias)
    #expect(throws:HistoryError.self) { try f.run("init",alias.path) }
    #expect(try Data(contentsOf:initial) == raw)
    #expect(try Data(contentsOf:alias) == raw)
    let copy = f.item("Copy.fixture")
    try f.run("init",initial.path,"--out",copy.path)
    let originalBytes = try Data(contentsOf:copy)
    #expect(throws:HistoryError.self) { try f.run("apply",copy.path,"--from",initial.path,"--op","Rename","--op","Other") }
    #expect(throws:HistoryError.self) { try f.run("budget",copy.path,"--bytes","4") }
    #expect(try Data(contentsOf:copy) == originalBytes)
}

@Test func historyCommandRecoversExactUnicodeSourceAfterInPlaceEnrollment() throws {
    let f = try CommandFixture()
    defer { try? FileManager.default.removeItem(at:f.directory) }
    let project = f.item("Title.fixture")
    let raw = try #require(#"{"version":1,"name":"東京","value":14}"#.data(using:.utf16))
    try raw.write(to:project)
    try f.run("init",project.path)
    let before = try Data(contentsOf:project)
    let history = try HistoryTimeline(data:before,tool:"tests")
    #expect(history.enrolled && history.current == raw)
    let out = f.item("Plain.fixture")
    try f.run("extract",project.path,"--original","--out",out.path)
    #expect(try Data(contentsOf:out) == raw)
    #expect(try Data(contentsOf:project) == before)
    #expect(throws:HistoryError.self) { try f.run("extract",project.path,"--out",out.path) }
}
