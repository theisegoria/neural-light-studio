import Foundation
import Testing
@testable import StudioKit

private func observation(_ value: Double, day: Int = 1, machine: String = "one", gate: String = "cpu",
                         dirty: Bool = false, hash: String? = nil, threshold: Double? = nil,
                         better: String = "lower") -> StudioBench.Record {
    .init(runID:UUID(),format:"studio.bench", schemaVersion:1, tool:Studio.cli, toolVersion:"0.1.0",
          gitCommit:"1234567", dirty:dirty, date:"2026-01-0\(day)T00:00:00.000Z",
          machine:.init(id:UUID(uuidString:"C440DBBC-93CE-4ADF-B972-938276C5DD27")!,model:machine, chip:"Test", memory:1024, os:"macOS", configuration:"Release"),
          gate:gate, metric:"test.latency", value:value, unit:"ms", better:hash == nil ? better : "exact",
          item:"0.2-S2", threshold:threshold, seed:1, hash:hash)
}

@Test func benchmarkBoardSeparatesMachinesAndDirtyRuns() throws {
    let clean = (1...5).map { observation(100,day:$0) }
    let mixed = clean + [observation(500,day:6,dirty:true), observation(200,day:7,machine:"two"), observation(11,day:8,gate:"gpu")]
    #expect(StudioBench.status(observation(104),history:mixed) == "regression")
    #expect(StudioBench.status(observation(103),history:mixed) == "stable")
    #expect(StudioBench.status(observation(104,machine:"other"),history:mixed) == "baseline needed")
    #expect(StudioBench.status(observation(6,threshold:5),history:[]) == "regression")
    #expect(StudioBench.status(observation(2,threshold:3,better:"higher"),history:[]) == "regression")
    #expect(StudioBench.status(observation(1,hash:"b"),history:[observation(1,hash:"a")]) == "regression")
    let board = try StudioBench.board(mixed)
    #expect(board.html == (try StudioBench.board(mixed.reversed())).html)
    let duplicate = try StudioBench.board(mixed+mixed)
    #expect(duplicate.markdown == board.markdown)
    #expect(board.regressions == 1)
    let simultaneous = [observation(110),observation(99)]
    #expect(try StudioBench.board(simultaneous).html == StudioBench.board(simultaneous.reversed()).html)
    #expect(!board.html.contains("<script"))
}

@Test func benchmarkReportEscapesTextAndRejectsInvalidHistory() throws {
    let data = try JSONEncoder().encode(observation(1,machine:"a|<script>"))
    let board = try StudioBench.board(StudioBench.read(data))
    #expect(board.html.contains("&lt;script&gt;"))
    #expect(board.markdown.contains("&#124;"))
    #expect(throws: StudioError.self) { try StudioBench.board([observation(1,hash:"")]) }
    #expect(throws: (any Error).self) { try StudioBench.read(Data("bad data\n".utf8)) }
    #expect(throws: StudioError.self) { try StudioBench.run(["--gate","guess"]) }
    #expect(throws: StudioError.self) { try StudioBench.run(["--out","a","--out","b"]) }
}

@Test func benchmarkDetectsRemovedAndRenamedMetrics() throws {
    let before = observation(100,day:1)
    var after = observation(99,day:2)
    after.metric = "test.renamed"
    let report = try StudioBench.board([after,before,after])
    #expect(report.count == 2)
    #expect(report.markdown.contains("missing"))
    let renamed = try StudioBench.board([before,after],aliases:["test.latency":"test.renamed"])
    #expect(!renamed.markdown.contains("missing"))
    #expect(renamed.markdown.contains("collecting"))
    #expect(throws: StudioError.self) { try StudioBench.board([before],aliases:["x":"y","y":"x"]) }
}

@Test func benchmarkRepeatEvidenceUsesIndependentRuns() throws {
    let history = (0..<5).map { _ in observation(100) } + [observation(104,day:2)]
    let repeats = (3...6).map { observation(103,day:$0) }
    let board = try StudioBench.board(history,repeats:repeats)
    #expect(board.regressions == 1 && board.confirmed == 1 && board.count == 6)
    let partial = Array(repeats.prefix(3))
    #expect(try StudioBench.board(history,repeats:partial+partial).pending == 1)
    let quiet = try StudioBench.board(history,repeats:partial+[observation(102,day:6)])
    #expect(quiet.confirmed == 0 && quiet.regressions == 1 && quiet.pending == 0)
    #expect(throws:StudioError.self) { try StudioBench.board(history,repeats:history) }
    let hard = try StudioBench.board([observation(30,threshold:20)],repeats:[])
    #expect(hard.confirmed == 1 && hard.pending == 0)
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
    defer { try? FileManager.default.removeItem(at:folder) }
    func save(_ name: String, _ rows: [StudioBench.Record]) throws -> String {
        let url = folder.appendingPathComponent(name)
        var data = Data()
        for record in rows { data.append(try JSONEncoder().encode(record)); data.append(10) }
        try data.write(to:url)
        return url.path
    }
    let out = folder.appendingPathComponent("report")
    let args = try ["report",save("history.jsonl",history),"--out",out.path,
                    "--confirm-with",save("repeats.jsonl",repeats),"--fail-on-confirmed"]
    #expect(throws:StudioError.self) { try StudioBench.run(args) }
    #expect(try Data(contentsOf:out.appendingPathComponent("index.md")) == Data(board.markdown.utf8))
}

/// A gate this tool cannot run gets the same message as a misspelt one.
@Test func benchmarkOnlyParsesRunnableGates() {
    for gate in ["long","unknown"] {
        do {
            _ = try StudioBench.run(["--gate",gate])
            Issue.record("Accepted an unsupported gate")
        } catch let error as StudioError {
            #expect(error.message == StudioBench.usage)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }
}
