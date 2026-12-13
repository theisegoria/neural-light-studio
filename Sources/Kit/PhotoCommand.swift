import CompanionFormat
import Foundation
import simd

/// `render-view`, `compare-photo` and `import-capture`: the Mac half of Light Reference.
enum PhotoCommand {
    static let names = ["render-view","compare-photo","import-capture"]
    static let help = """
      render-view <project> --camera <camera.json> --out <view.f32> [--direct] [--field <file.nlight>] [--width <pixels>] [--align <points.json>]
      compare-photo <project> <capture.lightreference> [--shot <NN>] [--mask <matte.png>] [--field <file.nlight>] [--width <pixels>] [--align <points.json>] [--no-direct] [--out <new-folder>] [--bench <history.jsonl>]
      import-capture <capture.lightreference> --project <project> [--role <name>]
    """

    /// Reads `--flag value` pairs and bare switches after the positional arguments.
    private static func options(_ args: ArraySlice<String>, values: Set<String>, switches: Set<String>) throws -> [String:String] {
        var result = [String:String](), rest = args
        while let key = rest.popFirst() {
            guard result[key] == nil else { throw StudioError(Engine.help) }
            if switches.contains(key) { result[key] = "1"; continue }
            guard values.contains(key), let value = rest.popFirst(), !value.isEmpty, !value.hasPrefix("--") else {
                throw StudioError(Engine.help)
            }
            result[key] = value
        }
        return result
    }

    private static func width(_ text: String?, default value: Int) throws -> Int {
        guard let text else { return value }
        guard let width = Int(text), (8...2048).contains(width) else { throw StudioError("Use a width of 8 to 2,048 pixels.") }
        return width
    }

    private static func json<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted,.sortedKeys,.withoutEscapingSlashes]
        return String(decoding:try encoder.encode(value),as:UTF8.self)
    }

    static func run(_ args: [String]) throws -> String {
        switch args[0] {
        case "render-view" where args.count >= 2:
            let o = try options(args.dropFirst(2),values:["--camera","--out","--field","--width","--align"],switches:["--direct"])
            guard let cameraPath = o["--camera"], let out = o["--out"] else { throw StudioError(Engine.help) }
            let project = try Project.read(Data(contentsOf:URL(fileURLWithPath:args[1])))
            var camera = try ShotCamera(Data(contentsOf:URL(fileURLWithPath:cameraPath)))
            guard camera.hasPose || o["--align"] != nil else {
                throw StudioError("This camera file records no pose, so there is no view to render.")
            }
            let target = try width(o["--width"],default:min(camera.imageSize[0],256))
            if target < camera.imageSize[0] {
                camera = camera.scaled(width:target,height:max(1,Int((Double(camera.imageSize[1])*Double(target)/Double(camera.imageSize[0])).rounded())))
            }
            let alignment = try o["--align"].map { try RigidAlignment.read(URL(fileURLWithPath:$0)).transform }
            let field = try o["--field"].map { try Data(contentsOf:URL(fileURLWithPath:$0)) }
            let view = try Engine.renderView(project,camera:camera,direct:o["--direct"] != nil,field:field,alignment:alignment)
            try view.image(gains:Engine.gains(project)).encoded().write(to:URL(fileURLWithPath:out),options:.withoutOverwriting)
            let hits = view.hit.filter { $0 }.count
            return "\(view.width) × \(view.height), \(hits) pixels on the scene, \(field == nil ? "CPU reference" : "neural field")\(o["--direct"] != nil ? " with direct light" : ""), exploratory · \(out)"

        case "compare-photo" where args.count >= 3:
            let o = try options(args.dropFirst(3),values:["--shot","--mask","--field","--width","--align","--out","--bench"],
                                switches:["--no-direct"])
            let project = try Project.read(Data(contentsOf:URL(fileURLWithPath:args[1])))
            let bundle = try CaptureBundle(url:URL(fileURLWithPath:args[2]))
            let shots = LightReferenceInfo.shots(bundle.manifest)
            let shot = o["--shot"] ?? shots[0]
            guard shots.contains(shot) else { throw StudioError("The capture has shots \(shots.joined(separator:", ")).") }
            let outFolder = o["--out"].map { URL(fileURLWithPath:$0) }
            if let outFolder, FileManager.default.fileExists(atPath:outFolder.path) { throw StudioError("Choose a new output folder.") }
            let full = try RadianceImage(bundle.data(LightReferenceInfo.radiancePath(shot)))
            var camera = try ShotCamera(bundle.data(LightReferenceInfo.cameraPath(shot)))
            guard camera.hasPose else {
                throw StudioError("Shot \(shot) records no camera pose, so it cannot be compared with a render.")
            }
            let photo = try full.downsampled(maxWidth:width(o["--width"],default:192))
            camera = camera.scaled(width:full.width,height:full.height).scaled(width:photo.width,height:photo.height)
            var warnings = [String]()
            if bundle.manifest.studio.linear == false { warnings.append("The capture says its photos are not linear.") }
            var alignment: simd_float4x4?
            if let path = o["--align"] {
                let fit = try RigidAlignment.read(URL(fileURLWithPath:path))
                alignment = fit.transform
                warnings.append(String(format:"Aligned from picked points, RMS %.3f m.",fit.rmsMeters))
            }
            let field = try o["--field"].map { try Data(contentsOf:URL(fileURLWithPath:$0)) }
            let direct = o["--no-direct"] == nil
            let view = try Engine.renderView(project,camera:camera,direct:direct,field:field,alignment:alignment)
            let matte = try o["--mask"].map { try PhotoCompare.matteMask(URL(fileURLWithPath:$0),width:photo.width,height:photo.height) }
            let result = try PhotoCompare.compare(project:project,photo:photo,render:view,
                                                  lampsOn:bundle.manifest.studio.lampsOn[shot],matte:matte,
                                                  captureId:bundle.manifest.captureId,shot:shot,direct:direct,
                                                  indirectSource:field == nil ? "cpu-reference" : "neural-field",warnings:warnings)
            let text = try json(result.report)
            if let outFolder {
                try FileManager.default.createDirectory(at:outFolder,withIntermediateDirectories:false)
                try Data(text.utf8).write(to:outFolder.appendingPathComponent("report.json"))
                try result.error.encoded().write(to:outFolder.appendingPathComponent("error.f32"))
                try result.fitted.encoded().write(to:outFolder.appendingPathComponent("render.f32"))
                try PhotoCompare.errorPNG(result.error).write(to:outFolder.appendingPathComponent("error.png"))
            }
            if let bench = o["--bench"] { try PhotoBench.append(result.report,to:URL(fileURLWithPath:bench)) }
            return text

        case "import-capture" where args.count >= 2:
            let o = try options(args.dropFirst(2),values:["--project","--role"],switches:[])
            guard let projectPath = o["--project"] else { throw StudioError(Engine.help) }
            let imported = try CaptureImport.run(bundle:URL(fileURLWithPath:args[1]).absoluteURL.standardizedFileURL,
                                                 project:URL(fileURLWithPath:projectPath).absoluteURL.standardizedFileURL,
                                                 role:o["--role"])
            return try json(imported)
        default: throw StudioError(Engine.help)
        }
    }
}

/// Copies a checked capture bundle beside a project and pins it in the project's references.
public enum CaptureImport {
    public struct Summary: Codable, Sendable {
        public let captureId, path, role, sha256: String
        public let shots: [String]
        public let bytes: Int
        public let hasRoom, hasLights: Bool
    }

    public static func defaultRole(_ manifest: CaptureManifest) -> String {
        "lightreference-"+manifest.captureId.prefix(8).lowercased()
    }

    /// Checks every hash, then copies the bundle to `captures/<name>` beside the project.
    /// Nothing is left behind when a check fails.
    public static func copy(bundle source: URL, besideProject project: URL) throws -> CaptureBundle {
        let bundle = try CaptureBundle(url:source)
        guard project.pathExtension == Studio.projectExtension else { throw StudioError("Choose a \(Studio.name) project.") }
        var name = source.deletingPathExtension().lastPathComponent
        name = String(name.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "-" })
        if name.isEmpty || name.hasPrefix("-") { name = "capture"+name }
        let folder = project.deletingLastPathComponent().appendingPathComponent("captures",isDirectory:true)
        let target = folder.appendingPathComponent(name+"."+CaptureBundle.fileExtension,isDirectory:true)
        do { return try bundle.copy(to:target) }
        catch let error as CaptureError { throw StudioError(error.message) }
    }

    /// The command-line path: copy, then record the reference with the same history
    /// `link` step every studio ships. The project must already keep history.
    public static func run(bundle source: URL, project: URL, role: String?) throws -> Summary {
        let checked: CaptureBundle
        do { checked = try CaptureBundle(url:source) } catch let error as CaptureError { throw StudioError(error.message) }
        let history = try HistoryTimeline(data:HistoryTimeline.file(project),tool:Studio.cli)
        guard history.enrolled else {
            throw StudioError("This project keeps no history, so it cannot record a capture. Run `history init` on it first.")
        }
        let name = role ?? defaultRole(checked.manifest)
        guard !history.references.contains(where:{ $0.role == name }) else {
            throw StudioError("The project already has a reference with role \(name).")
        }
        let copied = try copy(bundle:source,besideProject:project)
        do {
            _ = try HistoryCommand.run(["link",project.path,"--kind","capture","--role",name,"--file",copied.url.path],
                                       tool:Studio.cli,extensions:[Studio.projectExtension]) { bytes,_ in _ = try Project.read(bytes) }
        } catch {
            try? FileManager.default.removeItem(at:copied.url)
            throw error
        }
        let linked = try HistoryTimeline(data:HistoryTimeline.file(project),tool:Studio.cli)
        guard let reference = linked.references.first(where:{ $0.role == name }) else {
            throw StudioError("The capture was copied but the reference was not recorded.")
        }
        return Summary(captureId:copied.manifest.captureId,path:reference.path,role:reference.role,sha256:reference.sha256,
                       shots:LightReferenceInfo.shots(copied.manifest),bytes:copied.totalBytes,
                       hasRoom:copied.manifest.file(LightReferenceInfo.roomPath) != nil,
                       hasLights:copied.manifest.file(LightReferenceInfo.lightsPath) != nil)
    }
}

/// `studio.bench` records for a photo comparison, with gate `photo-compare` and no threshold.
enum PhotoBench {
    static func records(_ report: PhotoComparison, machine: StudioBench.Machine, commit: String, dirty: Bool,
                        date: Date = Date(), runID: UUID = UUID()) throws -> [StudioBench.Record] {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime,.withFractionalSeconds]
        let stamp = formatter.string(from:date)
        let rows: [(String,Double,String,String)] = [
            ("light.photo.medianAbsLog2",report.medianAbsLog2Error,"stops","lower"),
            ("light.photo.withinOneStop",report.shareWithinOneStop,"fraction","higher"),
            ("light.photo.pixels",Double(report.pixels),"pixels","higher")]
        return try rows.map { name,value,unit,better in
            let record = StudioBench.Record(runID:runID,format:"studio.bench",schemaVersion:1,tool:Studio.cli,toolVersion:"0.1.0",
                gitCommit:commit,dirty:dirty,date:stamp,machine:machine,gate:"photo-compare",metric:name,value:value,
                unit:unit,better:better,item:"light-reference",threshold:nil,seed:0,hash:nil)
            try record.validate()
            return record
        }
    }

    /// Appends to a JSON Lines history after checking that what is already there is valid.
    static func append(_ report: PhotoComparison, to url: URL) throws {
        let info = ProcessInfo.processInfo
        #if DEBUG
        let configuration = "Debug"
        #else
        let configuration = "Release"
        #endif
        // The comparison is not a timing, so no installation identifier is read: the
        // machine entry uses a fixed zero UUID and describes only model and system.
        let machine = StudioBench.Machine(id:UUID(uuid:(0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0)),model:sysctl("hw.model"),
                                          chip:sysctl("machdep.cpu.brand_string"),memory:info.physicalMemory,
                                          os:info.operatingSystemVersionString,configuration:configuration)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys,.withoutEscapingSlashes]
        var data = Data()
        for record in try records(report,machine:machine,commit:"unknown",dirty:true) {
            data.append(try encoder.encode(record))
            data.append(10)
        }
        let fm = FileManager.default
        var old = Data()
        if fm.fileExists(atPath:url.path) {
            old = try Data(contentsOf:url)
            guard old.isEmpty || old.last == 10 else { throw StudioError("History ends with an incomplete record. Original file preserved.") }
            _ = try StudioBench.read(old)
        }
        try (old+data).write(to:url,options:.atomic)
    }

    private static func sysctl(_ name: String) -> String {
        var size = 0
        guard sysctlbyname(name,nil,&size,nil,0) == 0, size > 0 else { return "unknown" }
        var bytes = [UInt8](repeating:0,count:size)
        guard sysctlbyname(name,&bytes,&size,nil,0) == 0 else { return "unknown" }
        return String(decoding:bytes.prefix { $0 != 0 },as:UTF8.self)
    }
}
