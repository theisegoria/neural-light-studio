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
    bench report <history.jsonl or project directory>... --out <new folder> [--aliases <map.json>] [--confirm-with <repeats.jsonl>] [--fail-on-regression | --fail-on-confirmed]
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

    /// Repeats never enter the five observations behind the original alert.
    struct Reference {
        static let repeatCount = 4
        let baseline, noise: Double
        let lowerIsBetter: Bool

        init(_ five: [Double], lowerIsBetter: Bool) {
            let center = median(five)
            baseline = center
            noise = max(abs(center)*0.01,1.4826*median(five.map { abs($0-center) }))
            self.lowerIsBetter = lowerIsBetter
        }

        func exceeds(_ value: Double, units: Double) -> Bool {
            let worse = lowerIsBetter ? value-baseline : baseline-value
            return worse > units*noise
        }

        /// The first observation must cross the original strict three-unit
        /// boundary. All four later runs must independently exceed two units.
        func followUp(_ value: Double, repeats: [Double]) -> Confirmation {
            guard exceeds(value,units:3) else { return .notRequired }
            guard repeats.count == Self.repeatCount else { return .pending }
            return repeats.allSatisfy { exceeds($0,units:2) } ? .confirmed : .notReproduced
        }
    }

    enum Confirmation: String {
        case immediate, pending, confirmed
        case notRequired = "not required"
        case notReproduced = "not reproduced"
    }

    struct Decision {
        let raw: String
        let confirmation: Confirmation
        let reference: Reference?

        init(_ raw: String, _ confirmation: Confirmation = .notRequired, reference: Reference? = nil) {
            self.raw = raw
            self.confirmation = confirmation
            self.reference = reference
        }
    }

    static func decide(_ current: Record, history: [Record], repeats: [Record]) -> Decision {
        func failedLimit(_ record: Record) -> Bool {
            guard let limit = record.threshold else { return false }
            return (record.better == "lower" && record.value > limit) ||
                   (record.better == "higher" && record.value < limit)
        }
        if failedLimit(current) { return Decision("regression",.immediate) }
        let previous = history.lazy.filter {
            !$0.dirty && $0.gitCommit != "unknown" && $0.group == current.group
        }.suffix(5)
        let hardRepeat = repeats.contains { failedLimit($0) || (current.better == "exact" && $0.hash != current.hash) }
        let fallback: Confirmation = hardRepeat ? .immediate : .notRequired
        guard let last = previous.last else { return Decision("baseline needed",fallback) }
        if current.better == "exact" {
            return last.hash == current.hash ? Decision("stable",fallback) : Decision("regression",.immediate)
        }
        guard previous.count == 5 else { return Decision("collecting",fallback) }
        let reference = Reference(previous.map(\.value),lowerIsBetter:current.better == "lower")
        let verdict = reference.exceeds(current.value,units:3) ? "regression" : "stable"
        let evidence = hardRepeat ? .immediate : reference.followUp(current.value,repeats:repeats.map(\.value))
        return Decision(verdict,evidence,reference:reference)
    }

    static func status(_ current: Record, history: [Record]) -> String {
        decide(current,history:history,repeats:[]).raw
    }

    static func read(_ data: Data) throws -> [Record] {
        let decoder = JSONDecoder()
        return try data.split(separator:10).map { line in
            let record = try decoder.decode(Record.self,from:Data(line))
            try record.validate()
            return record
        }
    }

    private static func observations(_ input: [Record], aliases: [String:String]) throws -> [Record] {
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
        return Array(unique.values)
    }

    struct Board {
        let markdown, html: String
        let regressions, count, confirmed, pending, repeatCount: Int
    }

    /// Reject stale or unrelated evidence. An incomplete metric remains pending
    /// even when other metrics in the same four runs have all their samples.
    private static func checkRepeats(_ repeats: [Record], against original: [Record],
                                     latest: [[String]:UUID]) throws {
        let ids = Set(original.map(\.runID))
        let candidates = Dictionary(uniqueKeysWithValues:original.compactMap { row in
            latest[row.seriesID] == row.runID ? (row.group,row) : nil
        })
        var runs = [UUID:Record](), perSeries = [[String]:Set<UUID>]()
        for row in repeats {
            guard !ids.contains(row.runID), let target = candidates[row.group],
                  !row.dirty, !target.dirty, row.gitCommit != "unknown", row.gitCommit == target.gitCommit,
                  row.date > target.date, row.toolVersion == target.toolVersion, row.item == target.item,
                  row.threshold == target.threshold else {
                throw StudioError("Use newer independent runs of the same clean revision and measurement settings as the latest observation.")
            }
            if let other = runs[row.runID], other.seriesID != row.seriesID || other.date != row.date ||
                other.gitCommit != row.gitCommit || other.toolVersion != row.toolVersion {
                throw StudioError("Inconsistent metadata for one repeat run.")
            }
            runs[row.runID] = row
            perSeries[row.seriesID,default:[]].insert(row.runID)
            guard perSeries[row.seriesID]!.count <= Reference.repeatCount else {
                throw StudioError("Supply at most four repeat runs per tool, machine, gate and seed.")
            }
        }
    }

    static func board(_ input: [Record], aliases: [String:String] = [:], repeats: [Record]? = nil) throws -> Board {
        guard !input.isEmpty else { throw StudioError("Supply at least one measured run.") }
        guard aliases.allSatisfy({ !$0.key.isEmpty && !$0.value.isEmpty && aliases[$0.value] == nil }) else {
            throw StudioError("Aliases must map old names directly to final metric names.")
        }
        let unique = try observations(input,aliases:aliases)
        let grouped = Dictionary(grouping:unique,by:\.group)
        let latestRun = Dictionary(grouping:unique,by:\.seriesID).mapValues { records in
            records.max { ($0.date,$0.runID.uuidString) < ($1.date,$1.runID.uuidString) }!.runID
        }
        let independent = try observations(repeats ?? [],aliases:aliases)
        if repeats != nil { try checkRepeats(independent,against:unique,latest:latestRun) }
        let byGroup = Dictionary(grouping:independent,by:\.group)
        func escaped(_ s: String) -> String {
            s.replacingOccurrences(of:"&",with:"&amp;").replacingOccurrences(of:"<",with:"&lt;")
                .replacingOccurrences(of:">",with:"&gt;").replacingOccurrences(of:"|",with:"&#124;")
        }
        func number(_ n: Double) -> String { String(format:"%.6g",locale:Locale(identifier:"en_US_POSIX"),n) }
        let note = "Status uses the original history only. A numeric alert exceeds three noise units. Four later measurements must each exceed two units against the same reference. Hash changes and limit violations are immediate."
        let heading = repeats == nil ? "" : " Confirmation |"
        var md = "# Studio benchmarks\n\n"
        if repeats != nil { md += note+"\n\n" }
        md += "| Machine | Tool | Gate | Metric | Latest | Limit | Runs | Status |"+heading+"\n|---|---|---|---|---:|---:|---:|---|"+(repeats == nil ? "" : "---|")+"\n"
        let htmlNote = repeats == nil ? "" : "<p>\(note)</p>"
        let htmlHeading = repeats == nil ? "" : "<th>Confirmation</th>"
        var html = """
        <!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width">
        <title>Studio benchmarks</title>
        <style>body{font:15px system-ui;margin:3vw;background:#10191d;color:#edf7f6}table{border-collapse:collapse;width:100%}td,th{padding:12px;text-align:left;border-bottom:1px solid #30434a;font-variant-numeric:tabular-nums}th{color:#a9cacc}svg{width:120px;height:35px}tr.bad{color:#ffb086}h1{letter-spacing:-.04em}small{color:#aec7ca}</style>
        <h1>Studio benchmarks</h1><p>Each row uses one machine, build configuration, gate and seed. Trends show up to 30 runs.</p>
        \(htmlNote)<table><thead><tr><th>Machine</th><th>Tool</th><th>Gate</th><th>Metric</th><th>Latest</th><th>Limit</th><th>Runs</th><th>Status</th>\(htmlHeading)<th>History</th></tr></thead><tbody>
        """
        var failures = 0, confirmed = 0, pending = 0
        for key in grouped.keys.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
            let series = grouped[key]!.sorted { ($0.date,$0.runID.uuidString) < ($1.date,$1.runID.uuidString) }
            let row = series.last!
            let samples = (byGroup[key] ?? []).sorted { ($0.date,$0.runID.uuidString) < ($1.date,$1.runID.uuidString) }
            let decision = latestRun[row.seriesID] == row.runID ?
                decide(row,history:Array(series.dropLast()),repeats:samples) : Decision("missing")
            let fail = decision.raw == "regression" || decision.confirmation == .immediate
            if fail { failures += 1 }
            if repeats != nil {
                if decision.confirmation == .confirmed || decision.confirmation == .immediate { confirmed += 1 }
                if decision.confirmation == .pending { pending += 1 }
            }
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
            var cells = [machine,row.tool,row.gate,metric,shown + " · " + provenance,row.threshold.map(number) ?? "—",String(series.count),decision.raw].map(escaped)
            if repeats != nil {
                var details = decision.confirmation.rawValue
                if let reference = decision.reference, decision.raw == "regression" {
                    details += " · \(samples.count)/\(Reference.repeatCount) · median \(number(reference.baseline)) · noise \(number(reference.noise))"
                }
                if !samples.isEmpty {
                    details += " · repeats " + samples.map { number($0.value) + ($0.hash.map { " · "+String($0.prefix(12)) } ?? "") }.joined(separator:", ")
                }
                cells.append(escaped(details))
            }
            md += "| " + cells.joined(separator:" | ") + " |\n"
            let trace = "<svg viewBox=\"0 0 120 35\" role=\"img\" aria-label=\"Recent measurements\"><polyline fill=\"none\" stroke=\"#63ddbd\" stroke-width=\"2\" points=\"\(points)\"/></svg>"
            html += "<tr class=\"\(fail ? "bad" : "ok")\"><td>"+cells.joined(separator:"</td><td>")+"</td><td>"+trace+"</td></tr>\n"
        }
        return Board(markdown:md,html:html+"</tbody></table></html>\n",regressions:failures,count:unique.count,
                     confirmed:confirmed,pending:pending,repeatCount:independent.count)
    }

    static func reportCommand(_ arguments: [String]) throws -> String {
        var inputs = [URL]()
        var output: URL?
        var aliasFile: URL?
        var confirmationFile: URL?
        var fail = false, failConfirmed = false
        var args = arguments.makeIterator()
        var options = Set<String>()
        while let token = args.next() {
            guard token.hasPrefix("-") else {
                inputs.append(URL(fileURLWithPath:token))
                continue
            }
            guard options.insert(token).inserted else { throw StudioError(verbatim:usage) }
            switch token {
            case "--fail-on-regression": fail = true
            case "--fail-on-confirmed": failConfirmed = true
            case "--out", "--aliases", "--confirm-with":
                guard let path = args.next(), !path.isEmpty, !path.hasPrefix("--") else {
                    throw StudioError(verbatim:usage)
                }
                let url = URL(fileURLWithPath:path)
                if token == "--out" { output = url }
                else if token == "--aliases" { aliasFile = url }
                else { confirmationFile = url }
            default: throw StudioError(verbatim:usage)
            }
        }
        let fm = FileManager.default
        guard let output, !inputs.isEmpty, !failConfirmed || (!fail && confirmationFile != nil) else {
            throw StudioError(verbatim:usage)
        }
        guard !fm.fileExists(atPath:output.path) else {
            throw StudioError("Choose a new report folder. \(output.path) already exists.")
        }
        var records = [Record]()
        var paths = Set<String>()
        for input in inputs {
            let url = input.hasDirectoryPath ? input.appendingPathComponent(".bench/history.jsonl") : input
            guard paths.insert(url.resolvingSymlinksInPath().standardizedFileURL.path).inserted else { continue }
            do { records += try read(Data(contentsOf:url)) }
            catch { throw StudioError("Cannot read \(url.path). \(error.localizedDescription)") }
        }
        let aliases = try aliasFile.map { try JSONDecoder().decode([String:String].self,from:Data(contentsOf:$0)) } ?? [:]
        let repeats = try confirmationFile.map { file in
            guard !file.hasDirectoryPath, !paths.contains(file.resolvingSymlinksInPath().standardizedFileURL.path) else {
                throw StudioError("Use a separate repeat history file.")
            }
            return try read(Data(contentsOf:file))
        }
        let result = try board(records,aliases:aliases,repeats:repeats)
        try fm.createDirectory(at:output,withIntermediateDirectories:false)
        try Data(result.markdown.utf8).write(to:output.appendingPathComponent("index.md"),options:.withoutOverwriting)
        try Data(result.html.utf8).write(to:output.appendingPathComponent("index.html"),options:.withoutOverwriting)
        let verdict = result.regressions == 1 ? "1 regression" : "\(result.regressions) regressions"
        if fail && result.regressions > 0 { throw StudioError("\(verdict). See \(output.path).") }
        let followUp = "\(result.confirmed) confirmed or immediate, \(result.pending) pending"
        if failConfirmed && (result.confirmed > 0 || result.pending > 0) {
            throw StudioError("\(followUp). See \(output.path).")
        }
        let recordsLabel = result.count == 1 ? "1 record" : "\(result.count) records"
        if repeats != nil { return "\(recordsLabel), \(verdict), \(result.repeatCount) repeat records, \(followUp) · \(output.path)" }
        return "\(recordsLabel), \(verdict) · \(output.path)"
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
        if arguments.first == "report" { return try reportCommand(Array(arguments.dropFirst())) }
        var args = arguments
        var gate = "cpu", output: URL?, seen = Set<String>()
        while !args.isEmpty {
            let a = args.removeFirst()
            guard seen.insert(a).inserted, let value = args.first, !value.hasPrefix("--") else {
                throw StudioError(verbatim:usage)
            }
            args.removeFirst()
            if a == "--out" { output = URL(fileURLWithPath:value) }
            else if a == "--gate", ["cpu","gpu","long"].contains(value) { gate = value }
            else { throw StudioError(verbatim:usage) }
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
            let record = Record(runID:runID,format:"studio.bench",schemaVersion:1,tool:Studio.cli,toolVersion:Studio.version,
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
