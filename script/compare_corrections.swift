// From the repository root:
// swift script/compare_corrections.swift .build/release/neural-light
// Only the exported products and the public CLI are used.
import Foundation

private struct Failure: Error, CustomStringConvertible { let description: String }
private struct Report: Decodable {
    struct Corrections: Decodable {
        struct Check: Decodable {
            let first, second, receivers: Int
            let firstWeight, secondWeight: Float
            let third: Int?
            let thirdWeight: Float?
            let corrected: ErrorRate
        }
        let bytes, budget: Int
        let jointFitPoses: Int?
        let checks: [Check]
    }
    let corrections: Corrections
}
private struct ErrorRate: Decodable { let relativeMSE: Double }
private struct Inspection: Decodable, Equatable {
    struct Measurement: Decodable, Equatable {
        struct Error: Decodable, Equatable { let relativeMSE: Double }
        let method: String
        let all, blocked: Error
    }
    let methods: [Measurement]
    let weights: [Float]
}
private struct Scores {
    var old = 0.0, new = 0.0
    var wins = 0, losses = 0, count = 0
    mutating func record(_ a: Double, _ b: Double) {
        old += a
        new += b
        count += 1
        if b < a - 1e-10 { wins += 1 }
        if b > a + 1e-10 { losses += 1 }
    }
    func summary(_ label: String) -> String {
        String(format: "%@  %d poses  %.7f → %.7f  %d lower, %d higher, %d tied",
               label, count, old / Double(count), new / Double(count), wins, losses, count-wins-losses)
    }
}

private func compare() throws {
    let files = FileManager.default
    guard CommandLine.arguments.count == 2, files.isExecutableFile(atPath: CommandLine.arguments[1])
    else { throw Failure(description: "Pass a built neural-light CLI and run from the checkout root.") }
    let cli = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
    let work = files.temporaryDirectory.appendingPathComponent("joint-" + UUID().uuidString)
    try files.createDirectory(at: work, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: work) }
    func run(_ args: String...) throws {
        let process = Process()
        process.executableURL = cli
        process.arguments = args
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Failure(description: "Failed " + args.joined(separator:" ")) }
    }
    func read<T: Decodable>(_ tag: T.Type, _ url: URL) throws -> T {
        try JSONDecoder().decode(tag, from: Data(contentsOf: url))
    }
    var grid = Scores(), other = Scores(), blocked = Scores()
    for name in ["Shutters","Gallery","Screen","ScreenRig"] {
        let project = "Examples/" + name + ".nlightproject"
        let dirs = ["independent", "joint"].map { work.appendingPathComponent(name + "-" + $0) }
        var fits = [Report.Corrections]()
        for (i, folder) in dirs.enumerated() {
            try run("state-bake", project, "--out", folder.path, "--condition-decoder",
                    i == 0 ? "--corrections" : "--joint-corrections")
            let report = try read(Report.self, folder.appendingPathComponent("Report.json")).corrections
            let data = try Data(contentsOf: folder.appendingPathComponent("States.nlrc"))
            guard report.bytes == data.count, data.count <= report.budget, (report.jointFitPoses != nil) == (i == 1)
            else { throw Failure(description: "Unexpected correction type or size for " + name) }
            fits.append(report)
        }
        let fields = try dirs.map { try Data(contentsOf: $0.appendingPathComponent("States.nlight")) }
        guard fields[0] == fields[1], fits[0].checks.count == fits[1].checks.count, !fits[0].checks.isEmpty
        else { throw Failure(description: "Different base fields or sampled poses for " + name) }
        var checks = Scores(), poses = Scores(), walls = Scores()
        for (a,b) in zip(fits[0].checks, fits[1].checks) {
            guard a.first == b.first, a.second == b.second, a.third == b.third, a.receivers == b.receivers,
                  a.firstWeight == b.firstWeight, a.secondWeight == b.secondWeight, a.thirdWeight == b.thirdWeight
            else { throw Failure(description: "Different grids for " + name) }
            checks.record(a.corrected.relativeMSE, b.corrected.relativeMSE)
            grid.record(a.corrected.relativeMSE, b.corrected.relativeMSE)
        }
        // Off-grid poses inspect every held-out receiver. The mutually exclusive
        // shutter variants never move together. The fourth Shutters row is a no-op.
        let screen = name.hasPrefix("Screen")
        let groups = screen ? [[0],[1,2],[3]] : [[0,1],[2]]
        for j in 0..<32 {
            var weights = [Double](repeating: 0, count: name == "Gallery" ? 3 : 4)
            let chosen = groups.indices.filter { !screen || j % 4 != 0 || $0 != (j / 4) % 3 }
            for (k, group) in chosen.enumerated() {
                let v = (sqrt([2.0,3,5][k]) * Double(j+1)).truncatingRemainder(dividingBy: 1)
                let options = groups[group]
                weights[options[(j/2+k) % options.count]] = (100000 * (0.08 + 0.88*v)).rounded() / 100000
            }
            let values = weights.map { String($0) }.joined(separator: ",")
            let reports = try dirs.map { folder in
                let file = folder.appendingPathComponent("sample-\(j).json")
                try run("state-compare", project, folder.path, values, "--out", file.path)
                return try read(Inspection.self, file)
            }
            guard reports[0].weights == reports[1].weights,
                  reports[0].methods.first == reports[1].methods.first,
                  let a = reports[0].methods.first(where: { $0.method == "corrected" }),
                  let b = reports[1].methods.first(where: { $0.method == "corrected" })
            else { throw Failure(description: "Different pose or missing correction for " + name) }
            poses.record(a.all.relativeMSE,b.all.relativeMSE)
            other.record(a.all.relativeMSE,b.all.relativeMSE)
            walls.record(a.blocked.relativeMSE,b.blocked.relativeMSE)
            blocked.record(a.blocked.relativeMSE,b.blocked.relativeMSE)
        }
        print("\(name)  \(fits[0].bytes) → \(fits[1].bytes) bytes")
        print(checks.summary("  Active cells"))
        print(poses.summary("  All held out"))
        print(walls.summary("  Blocked subset"))
    }
    print(grid.summary("Grid"))
    print(other.summary("Off grid"))
    print(blocked.summary("Blocked off grid"))
}

do { try compare() }
catch {
    FileHandle.standardError.write(Data("\(error)\n".utf8))
    exit(1)
}
