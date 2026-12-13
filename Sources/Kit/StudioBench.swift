// Vendored studio.bench v1. This file is identical across the seven standalone tools.
import Foundation
import CryptoKit
import Darwin

struct BenchMetric {
    let name: String
    let value: Double
    let unit: String
    let better: String
    let threshold: Double?
    let hash: String?

    init(_ name: String, _ value: Double, _ unit: String, better: String = "lower",
         threshold: Double? = nil, hash: String? = nil) {
        self.name = name
        self.value = value
        self.unit = unit
        self.better = better
        self.threshold = threshold
        self.hash = hash
    }

    static func bytes(_ name: String, _ data: Data) -> Self {
        let digest = SHA256.hash(data: data).map { String(format:"%02x", $0) }.joined()
        return Self(name, Double(data.count), "bytes", better:"exact", hash:digest)
    }
}

public enum StudioBench {
    struct Machine: Codable, Hashable {
        let id: UUID
        let model: String
        let chip: String
        let memory: UInt64
        let os: String
        let configuration: String
    }

    struct Record: Codable, Equatable {
        let runID: UUID
        let format: String
        let schemaVersion: Int
        let tool: String
        let toolVersion: String
        let gitCommit: String
        let dirty: Bool
        let date: String
        let machine: Machine
        let gate: String
        var metric: String
        let value: Double
        let unit: String
        let better: String
        let item: String
        let threshold: Double?
        let seed: Int
        let hash: String?

        var seriesID: [String] {
            [tool, machine.id.uuidString, machine.model, machine.chip, String(machine.memory), machine.os,
             machine.configuration, gate, String(seed)]
        }

        var group: [String] {
            [tool, machine.id.uuidString, machine.model, machine.chip, String(machine.memory), machine.os,
             machine.configuration, gate, metric, unit, better, String(seed)]
        }

        func validate() throws {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime,.withFractionalSeconds]
            guard let timestamp = formatter.date(from:date), formatter.string(from:timestamp) == date,
                  date.hasSuffix("Z") else { throw StudioError("Invalid benchmark timestamp.") }
            if let hash {
                guard hash.utf8.count == 64, hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                    throw StudioError("Expected a lowercase SHA-256 digest.")
                }
            }
            guard gitCommit == "unknown" || ((7...64).contains(gitCommit.utf8.count) &&
                      gitCommit.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })) else {
                throw StudioError("Expected a Git commit hash or unknown.")
            }
            guard format == "studio.bench", schemaVersion == 1, value.isFinite,
                  ["lower","higher","exact"].contains(better),
                  better != "exact" || hash != nil,
                  !tool.isEmpty, !metric.isEmpty, group.allSatisfy({ !$0.contains("\n") && !$0.contains("\r") })
            else { throw StudioError("Invalid or unsupported benchmark record.") }
        }
    }

    public static let usage = """
    bench [--gate cpu|gpu] [--out history.jsonl]
    bench report <history.jsonl or project directory>... --out <new folder> [--aliases <map.json>] [--fail-on-regression]
    """

    private static func command(_ path: String, _ args: [String]) -> String? {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath:path)
        process.arguments = args
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(decoding:data,as:UTF8.self).trimmingCharacters(in:.whitespacesAndNewlines)
    }

    // A random installation identifier separates two otherwise identical Macs.
    // No serial number, hostname, account name or hardware identifier is collected.
    private static func installation() throws -> UUID {
        let fm = FileManager.default
        let support = try fm.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:true)
        let folder = support.appendingPathComponent("StudioBench",isDirectory:true)
        try fm.createDirectory(at:folder,withIntermediateDirectories:true)
        let path = folder.appendingPathComponent("installation.txt")
        let fd = open(path.path,O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK,0o600)
        guard fd >= 0 else { throw StudioError("Unable to access the benchmark installation ID.") }
        let file = FileHandle(fileDescriptor:fd,closeOnDealloc:false)
        defer { try? file.close() }
        var info = stat()
        guard flock(fd,LOCK_EX) == 0, fstat(fd,&info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_size <= 36 else { throw StudioError("Invalid local benchmark installation file.") }
        let bytes = try file.readToEnd() ?? Data()
        if bytes.isEmpty {
            let id = UUID()
            try file.write(contentsOf:Data(id.uuidString.utf8))
            try file.synchronize()
            return id
        }
        guard let id = UUID(uuidString:String(decoding:bytes,as:UTF8.self)) else {
            throw StudioError("Invalid local benchmark installation ID.")
        }
        return id
    }

    private static func metadata() throws -> (Machine, String, Bool) {
        let info = ProcessInfo.processInfo
        #if DEBUG
        let configuration = "Debug"
        #else
        let configuration = "Release"
        #endif
        let machine = try Machine(id:installation(),model:command("/usr/sbin/sysctl",["-n","hw.model"]) ?? "unknown",
                              chip:command("/usr/sbin/sysctl",["-n","machdep.cpu.brand_string"]) ?? "unknown",
                              memory:info.physicalMemory, os:info.operatingSystemVersionString,
                              configuration:configuration)
        guard FileManager.default.fileExists(atPath:".git"),
              let studio = try? String(contentsOfFile:"Sources/Kit/Studio.swift",encoding:.utf8),
              studio.contains(Studio.identifier),
              let sha = command("/usr/bin/git",["--no-optional-locks","rev-parse","--verify","HEAD"]),
              let changes = command("/usr/bin/git",["--no-optional-locks","status","--porcelain"])
        else { return (machine, "unknown", true) }
        return (machine,sha,!changes.isEmpty)
    }

    static func median(_ numbers: [Double]) -> Double {
        let ordered = numbers.sorted()
        return ordered[(ordered.count-1)/2]/2 + ordered[ordered.count/2]/2
    }

    static func status(_ current: Record, history: [Record]) -> String {
        if let limit = current.threshold {
            if current.better == "lower" && current.value > limit { return "regression" }
            if current.better == "higher" && current.value < limit { return "regression" }
        }
        let previous = history.lazy.filter {
            !$0.dirty && $0.gitCommit != "unknown" && $0.group == current.group
        }.suffix(5)
        guard let last = previous.last else { return "baseline needed" }
        if current.better == "exact" { return last.hash == current.hash ? "stable" : "regression" }
        guard previous.count == 5 else { return "collecting" }
        let baseline = median(previous.map(\.value))
        let mad = median(previous.map { abs($0.value-baseline) })
        let noise = max(abs(baseline)*0.01,1.4826*mad)
        let worse = current.better == "lower" ? current.value-baseline : baseline-current.value
        return worse > 3*noise ? "regression" : "stable"
    }

    static func read(_ data: Data) throws -> [Record] {
        let decoder = JSONDecoder()
        return try data.split(separator:10).map { line in
            let record = try decoder.decode(Record.self,from:Data(line))
            try record.validate()
            return record
        }
    }

    static func board(_ input: [Record], aliases: [String:String] = [:]) throws -> (markdown: String, html: String, regressions: Int, count: Int) {
        guard !input.isEmpty else { throw StudioError("Supply at least one measured run.") }
        guard aliases.allSatisfy({ !$0.key.isEmpty && !$0.value.isEmpty && aliases[$0.value] == nil }) else {
            throw StudioError("Aliases must map old names directly to final metric names.")
        }
        var unique = [[String]:Record]()
        for var row in input {
            row.metric = aliases[row.metric] ?? row.metric
            try row.validate()
            let identity = [row.runID.uuidString,row.tool,row.metric]
            if let other = unique[identity], other != row {
                throw StudioError("Conflicting observations for one benchmark run.")
            }
            unique[identity] = row
        }
        let grouped = Dictionary(grouping:unique.values,by:\.group)
        let latestRun = Dictionary(grouping:unique.values,by:\.seriesID).mapValues { records in
            records.max { ($0.date,$0.runID.uuidString) < ($1.date,$1.runID.uuidString) }!.runID
        }
        func escaped(_ s: String) -> String {
            s.replacingOccurrences(of:"&",with:"&amp;").replacingOccurrences(of:"<",with:"&lt;")
                .replacingOccurrences(of:">",with:"&gt;").replacingOccurrences(of:"|",with:"&#124;")
        }
        func number(_ n: Double) -> String { String(format:"%.6g",locale:Locale(identifier:"en_US_POSIX"),n) }
        var md = "# Studio benchmarks\n\n"
        md += "| Machine | Tool | Gate | Metric | Latest | Limit | Runs | Status |\n|---|---|---|---|---:|---:|---:|---|\n"
        var html = """
        <!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width">
        <title>Studio benchmarks</title>
        <style>body{font:15px system-ui;margin:3vw;background:#10191d;color:#edf7f6}table{border-collapse:collapse;width:100%}td,th{padding:12px;text-align:left;border-bottom:1px solid #30434a;font-variant-numeric:tabular-nums}th{color:#a9cacc}svg{width:120px;height:35px}tr.bad{color:#ffb086}h1{letter-spacing:-.04em}small{color:#aec7ca}</style>
        <h1>Studio benchmarks</h1><p>Each row uses one machine, build configuration, gate and seed. Trends show up to 30 runs.</p>
        <table><thead><tr><th>Machine</th><th>Tool</th><th>Gate</th><th>Metric</th><th>Latest</th><th>Limit</th><th>Runs</th><th>Status</th><th>History</th></tr></thead><tbody>
        """
        var failures = 0
        for key in grouped.keys.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
            let series = grouped[key]!.sorted { ($0.date,$0.runID.uuidString) < ($1.date,$1.runID.uuidString) }
            let row = series.last!
            let verdict = latestRun[row.seriesID] == row.runID ? status(row,history:Array(series.dropLast())) : "missing"
            let fail = verdict == "regression"
            if fail { failures += 1 }
            let values = series.suffix(30).map(\.value)
            let lo = values.min()!, hi = values.max()!
            let points = values.enumerated().map { i,v -> String in
                let x = 2 + 116*Double(i)/Double(max(1,values.count-1))
                let y = hi == lo ? 17 : 32 - 29*((v/2-lo/2)/(hi/2-lo/2))
                return "\(number(x)),\(number(y))"
            }.joined(separator:" ")
            let machine = "\(row.machine.id.uuidString.prefix(8)) · \(row.machine.chip) · \(row.machine.model) · \(row.machine.memory/1073741824) GiB · \(row.machine.os) · \(row.machine.configuration)"
            let metric = "\(row.metric) · seed \(row.seed)"
            let shown = number(row.value)+" "+row.unit+(row.hash.map { " · "+String($0.prefix(12)) } ?? "")
            let provenance = "\(row.date) · \(row.gitCommit.prefix(8))" + (row.dirty ? " · working copy" : "")
            let cells = [machine,row.tool,row.gate,metric,shown + " · " + provenance,row.threshold.map(number) ?? "—",String(series.count),verdict].map(escaped)
            md += "| " + cells.joined(separator:" | ") + " |\n"
            let trace = "<svg viewBox=\"0 0 120 35\" role=\"img\" aria-label=\"Recent measurements\"><polyline fill=\"none\" stroke=\"#63ddbd\" stroke-width=\"2\" points=\"\(points)\"/></svg>"
            html += "<tr class=\"\(fail ? "bad" : "ok")\"><td>"+cells.joined(separator:"</td><td>")+"</td><td>"+trace+"</td></tr>\n"
        }
        return (md,html+"</tbody></table></html>\n",failures,unique.count)
    }

    private static func save(_ data: Data, to url: URL) throws {
        guard url.isFileURL, url.pathExtension == "jsonl" else { throw StudioError("Choose a .jsonl history file.") }
        try FileManager.default.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard descriptor >= 0 else { throw StudioError("Cannot open the history for appending.") }
        let file = FileHandle(fileDescriptor:descriptor,closeOnDealloc:false)
        defer { try? file.close() }
        var metadata = stat()
        guard fstat(descriptor,&metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG, metadata.st_nlink == 1, flock(descriptor, LOCK_EX) == 0
        else { throw StudioError("Expected a regular, writable history file.") }
        let old = try file.readToEnd() ?? Data()
        if !old.isEmpty {
            guard old.last == 10 else { throw StudioError("History ends with an incomplete record. Original file preserved.") }
            _ = try read(old)
        }
        try file.seekToEnd()
        do {
            try file.write(contentsOf:data)
            try file.synchronize()
        } catch {
            try? file.truncate(atOffset: UInt64(old.count))
            throw error
        }
    }

    public static func run(_ arguments: [String]) throws -> String {
        let fm = FileManager.default
        var args = arguments
        let report = args.first == "report"
        if report { args.removeFirst() }
        var gate = "cpu", aliasFile: URL?, output: URL?, fail = false, inputs = [URL](), seen = Set<String>()
        while !args.isEmpty {
            let a = args.removeFirst()
            if !a.hasPrefix("-"), report { inputs.append(URL(fileURLWithPath:a)); continue }
            guard seen.insert(a).inserted else { throw StudioError(usage) }
            if a == "--fail-on-regression", report { fail = true; continue }
            guard let value = args.first, !value.hasPrefix("--") else { throw StudioError(usage) }
            args.removeFirst()
            if a == "--out" { output = URL(fileURLWithPath:value) }
            else if a == "--aliases", report { aliasFile = URL(fileURLWithPath:value) }
            else if a == "--gate", !report, ["cpu","gpu","long"].contains(value) { gate = value }
            else { throw StudioError(usage) }
        }
        if report {
            guard let output, !inputs.isEmpty, !fm.fileExists(atPath:output.path) else { throw StudioError(usage) }
            var records = [Record]()
            var paths = Set<String>()
            for input in inputs {
                let url = (input.hasDirectoryPath ? input.appendingPathComponent(".bench/history.jsonl") : input)
                guard paths.insert(url.resolvingSymlinksInPath().standardizedFileURL.path).inserted else { continue }
                records += try read(Data(contentsOf:url))
            }
            let aliases = try aliasFile.map { try JSONDecoder().decode([String:String].self,from:Data(contentsOf:$0)) } ?? [:]
            let result = try board(records,aliases:aliases)
            try fm.createDirectory(at:output,withIntermediateDirectories:false)
            try Data(result.markdown.utf8).write(to:output.appendingPathComponent("index.md"),options:.withoutOverwriting)
            try Data(result.html.utf8).write(to:output.appendingPathComponent("index.html"),options:.withoutOverwriting)
            if fail && result.regressions > 0 { throw StudioError("\(result.regressions) regressions. See \(output.path).") }
            return "\(result.count) records, \(result.regressions) regressions · \(output.path)"
        }
        let destination = output ?? URL(fileURLWithPath:".bench/history.jsonl")
        let (machine,revision,dirty) = try metadata()
        let runID = UUID()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime,.withFractionalSeconds]
        let date = formatter.string(from:Date())
        let (measurements,seed) = try measure(gate)
        var data = Data()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys,.withoutEscapingSlashes]
        for item in measurements {
            let record = Record(runID:runID,format:"studio.bench",schemaVersion:1,tool:Studio.cli,toolVersion:"0.1.0",
                gitCommit:revision,dirty:dirty,date:date,machine:machine,gate:gate,metric:item.name,value:item.value,
                unit:item.unit,better:item.better,item:"0.2-S2",threshold:item.threshold,seed:seed,hash:item.hash)
            try record.validate()
            data.append(try encoder.encode(record))
            data.append(10)
        }
        try save(data,to:destination)
        return "\(measurements.count) records · \(destination.path)"
    }
}
