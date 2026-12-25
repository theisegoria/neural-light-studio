import Foundation
import Testing
@testable import StudioKit

// Keep this test self-contained when vendored into the standalone studio.
private struct ReplayEdits {
    var state: UInt64

    mutating func pick(_ count: Int) -> Int {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Int(state >> 32) % count
    }

    mutating func change(_ old: Double, _ ticks: ClosedRange<Int>, scale: Double = 1) -> Double {
        let index = pick(ticks.count)
        let next = Double(ticks.lowerBound + index) / scale
        guard next == old else { return next }
        return Double(ticks.lowerBound + (index + 1) % ticks.count) / scale
    }

    mutating func apply(_ kind: Int, step: Int, to p: inout Project, curve: LightCurves) throws -> String {
        switch kind {
        case 0:
            // Cross the version boundary and test pruning out-of-range gains.
            p["layers"] = Double(p["layers"] <= 8 ? 9 + pick(24) : 2 + pick(7))
            if p["layers"] > 8 { p["lamp8"] = Double(1 + pick(30))/10 }
            return "Resize layers"
        case 1:
            p = try curve.applying(to:p,at:Float(step+1))
            return "Apply scripted gain"
        case 2:
            p["lamp1"] = change(p["lamp1"],1...60,scale:20)
            return "Second light gain"
        case 3:
            p["height"] = change(p["height"],6...37,scale:20)
            return "Occluder height"
        case 4:
            p["rays"] = change(p["rays"]/8,1...32)*8
            return "Sampling rays"
        case 5:
            p["epochs"] = change(p["epochs"],1...50)
            return "Training epochs"
        case 6:
            p["exposure"] = change(p["exposure"],-30...40,scale:10)
            return "Exposure"
        default:
            p["level"] = change(p["level"],2...4)
            return "Grid resolution"
        }
    }
}

@Test func projectHistoryReplayLighting() throws {
    let count = ProcessInfo.processInfo.environment["STUDIO_HISTORY_LONG"] == "1" ? 1_000 : 3
    let initial = Project()
    let start = try initial.encoded()
    let source = #"{"format":"neurallight.curves","schemaVersion":1,"layers":{"lamp0":{"kind":"scripted","keys":[[0,0],[50,2]]}}}"#
    let curve = try LightCurves(Data(source.utf8))
    for trial in 0..<count {
        let seed = UInt64(761 + trial)
        var edits = ReplayEdits(state:seed)
        var project = initial
        var history = try HistoryTimeline(data:start,tool:Studio.cli)
        history.enable()
        var states = [start]
        var kinds = Set<String>()
        var bag = Array(0..<8)
        for step in 0..<50 {
            // A shuffled bag guarantees coverage, even in the short suite.
            if step.isMultiple(of:bag.count) {
                for i in stride(from:bag.count-1,through:1,by:-1) {
                    bag.swapAt(i,edits.pick(i+1))
                }
            }
            let op = try edits.apply(bag[step % bag.count],step:step,to:&project,curve:curve)
            let data = try project.encoded()
            guard data != states[step], try Project.read(data) == project else {
                throw StudioError("Seed \(seed), step \(step). \(op) was unchanged or failed project validation.")
            }
            try history.record(data,op:op,params:["seed":String(seed),"step":String(step)])
            guard history.current == data else { throw StudioError("Seed \(seed), step \(step). Inexact save.") }
            kinds.insert(op)
            states.append(data)
        }
        // Old readers ignore the envelope. Exercise durable undo after reopening.
        let saved = try history.encoded()
        history = try HistoryTimeline(data:saved,tool:Studio.cli)
        guard kinds.count == 8, history.enrolled, history.steps.count == 50,
              history.cursor == 50, history.current == states[50],
              try Project.read(saved).encoded() == states[50] else {
            throw StudioError("Seed \(seed). Lost edits after reopening.")
        }
        for i in (0..<50).reversed() {
            try history.undo()
            guard history.cursor == i, history.current == states[i] else {
                throw StudioError("Seed \(seed). Undo did not restore step \(i) byte for byte.")
            }
        }
        let undone = try history.encoded()
        history = try HistoryTimeline(data:undone,tool:Studio.cli)
        guard history.cursor == 0, history.steps.count == 50, history.current == start,
              try Project.read(undone).encoded() == start else {
            throw StudioError("Seed \(seed). Reopening lost the start or the redo chain.")
        }
        for i in 1...50 {
            try history.redo()
            guard history.cursor == i, history.current == states[i] else {
                throw StudioError("Seed \(seed). Redo did not restore step \(i) byte for byte.")
            }
        }
    }
}

@Test func projectHistoryReadsPlainAndEnrolledDocuments() throws {
    var project = Project()
    project.name = "試作"
    // Only a top-level suite key denotes saved history.
    project.values["suite"] = 1
    let plain = try project.encoded()
    var history = try HistoryTimeline(data: plain, tool: Studio.cli)
    history.enable()
    let saved = try history.encoded()
    for encoding in [String.Encoding.utf8, .utf16, .utf16LittleEndian, .utf16BigEndian,
                     .utf32, .utf32LittleEndian, .utf32BigEndian] {
        for bytes in [plain, saved] {
            let input = try #require(String(decoding: bytes, as: UTF8.self).data(using: encoding))
            #expect(try Project.read(input) == project)
        }
    }
}

@Test func projectHistoryRejectsConflictingAndMalformedDocuments() throws {
    let plain = try Project().encoded()
    var history = try HistoryTimeline(data: plain, tool: Studio.cli)
    history.enable()
    var fields = try #require(JSONSerialization.jsonObject(with: history.encoded()) as? [String: Any])
    fields["name"] = "外部の変更"
    let conflict = try JSONSerialization.data(withJSONObject: fields)
    #expect(throws: HistoryError.self) { try Project.read(conflict) }
    let escaped = String(decoding: conflict, as: UTF8.self)
        .replacingOccurrences(of: #""suite":"#, with: #""su\u0069te":"#)
    let utf16 = try #require(escaped.data(using: .utf16))
    #expect(throws: HistoryError.self) { try Project.read(utf16) }

    fields["suite"] = NSNull()
    let malformed = try JSONSerialization.data(withJSONObject: fields)
    #expect(throws: (any Error).self) { try Project.read(malformed) }
}
