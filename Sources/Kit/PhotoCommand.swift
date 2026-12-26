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

    fileprivate static func json<T: Encodable>(_ value: T) throws -> String {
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
            guard camera.hasPose else {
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
            let output = o["--out"].map { URL(fileURLWithPath: $0) }
            if let output, FileManager.default.fileExists(atPath: output.path) { throw StudioError("Choose a new output folder.") }
            let options = PhotoOptions(shot: o["--shot"], width: try width(o["--width"], default: 192),
                                       direct: o["--no-direct"] == nil,
                                       mask: o["--mask"].map { URL(fileURLWithPath: $0) },
                                       field: o["--field"].map { URL(fileURLWithPath: $0) },
                                       alignment: o["--align"].map { URL(fileURLWithPath: $0) })
            let result = try options.compare(project, capture: URL(fileURLWithPath: args[2]))
            let text = try json(result.report)
            if let output { try result.export(to: output) }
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

/// Shared input for the Compare inspector and the compare-photo command.
public struct PhotoOptions: Equatable, Sendable {
    public var shot: String?
    public var width: Int
    public var direct: Bool
    public var mask, field, alignment: URL?

    public init(shot: String? = nil, width: Int = 192, direct: Bool = true,
                mask: URL? = nil, field: URL? = nil, alignment: URL? = nil) {
        self.shot = shot
        self.width = width
        self.direct = direct
        self.mask = mask
        self.field = field
        self.alignment = alignment
    }

    /// Resolve a saved reference only while the project pin still matches it.
    public static func resolve(_ reference: HistoryReference, relativeTo project: URL) throws -> URL {
        guard reference.kind == "capture", reference.status(relativeTo: project) == "current" else {
            throw StudioError("The photo capture is missing or changed. Check its reference in Project History.")
        }
        return project.deletingLastPathComponent().appendingPathComponent(reference.path, isDirectory: true)
    }

    /// Bind the shot picker to the exact manifest it displayed. The same
    /// capture ID and shot names can survive edits to lamp assignments or
    /// replacement of the camera and radiance files in a copied package.
    public struct Selection: Sendable {
        public let shots: [String]
        fileprivate let manifestSHA256: String

        public init(capture url: URL, reference: HistoryReference? = nil) throws {
            let snapshot = try CaptureBundle.readManifestSnapshot(at: url)
            if let reference, reference.kind != "capture" || reference.sha256 != snapshot.sha256 {
                throw StudioError("The photo capture is missing or changed. Check its reference in Project History.")
            }
            shots = LightReferenceInfo.shots(snapshot.manifest)
            manifestSHA256 = snapshot.sha256
        }
    }

    public func compare(_ project: Project, capture url: URL) throws -> PhotoCompare.Result {
        try compare(project, capture: url, selection: nil)
    }

    public func compare(_ project: Project, capture url: URL, selection: Selection?) throws -> PhotoCompare.Result {
        guard (8...2048).contains(width) else { throw StudioError("Use a width of 8 to 2,048 pixels.") }
        try Task.checkCancellation()
        // Validate every payload, then compare the digest from that same
        // verified bundle. Never reopen the manifest to approve a result.
        let bundle = try CaptureBundle(url: url)
        if let selection, selection.manifestSHA256 != bundle.manifestSHA256 {
            throw StudioError(String(localized: "The capture changed after you chose it. Select it again to review the current shots."))
        }
        let shots = LightReferenceInfo.shots(bundle.manifest)
        guard let selected = shot ?? shots.first, shots.contains(selected) else {
            throw StudioError("The capture has shots \(shots.joined(separator: ", ")).")
        }
        let full = try RadianceImage(bundle.data(LightReferenceInfo.radiancePath(selected)))
        var camera = try ShotCamera(bundle.data(LightReferenceInfo.cameraPath(selected)))
        guard camera.hasPose else {
            throw StudioError("Shot \(selected) records no camera pose, so it cannot be compared with a render.")
        }
        // The capture stores intrinsics in pixels of the merged radiance image.
        // Rescaling a mismatched or rotated take would silently change its rays.
        guard camera.imageSize == [full.width, full.height] else {
            throw StudioError(String(localized: "The camera dimensions do not match the merged photo. Choose a matching camera and photo from the same shot."))
        }
        // Reject glossy and emissive source samples before they can brighten a
        // neighbouring matte surface in the reduced comparison.
        let sourceMatte = try mask.map { try PhotoCompare.matteMask($0, width: full.width, height: full.height) }
        let (photo, matte) = try full.downsampled(maxWidth: width, matte: sourceMatte)
        camera = camera.scaled(width: photo.width, height: photo.height)
        var warnings = [String]()
        if bundle.manifest.studio.linear == false { warnings.append("The capture says its photos are not linear.") }
        var transform: simd_float4x4?
        if let alignment {
            let fit = try RigidAlignment.read(alignment)
            transform = fit.transform
            warnings.append(String(format: "Aligned from picked points, RMS %.3f m.", fit.rmsMeters))
        }
        let model = try field.map { try Data(contentsOf: $0) }
        try Task.checkCancellation()
        let view = try Engine.renderView(project, camera: camera, direct: direct, field: model, alignment: transform)
        try Task.checkCancellation()
        let result = try PhotoCompare.compare(project: project, photo: photo, render: view,
                                              lampsOn: bundle.manifest.studio.lampsOn[selected], matte: matte,
                                              captureId: bundle.manifest.captureId, shot: selected, direct: direct,
                                              indirectSource: model == nil ? "cpu-reference" : "neural-field", warnings: warnings)
        // Read ground truth strictly after rendering and fitting. It cannot
        // influence the lamp selection, optimization or fitted image.
        guard let entry = bundle.manifest.file("calibration.json"), entry.role == "synthetic-truth" else { return result }
        var report = result.report
        if !direct || model != nil || matte != nil || transform != nil || photo.width != full.width {
            report.warnings.append("For the synthetic check use direct light, the CPU reference and full resolution without a mask or alignment.")
        } else if entry.bytes <= 16_384,
                  let truth = try? JSONDecoder().decode(PhotoTruth.self, from: bundle.data(entry.path)),
                  let check = try truth.check(project, manifest: bundle.manifest, report: report) {
            report.calibration = check
            report.notice = "Exploratory. This synthetic check measures recovery of injected lamp scales. It does not establish camera accuracy or real-room lighting quality."
        } else {
            report.warnings.append("The synthetic reference does not match this project, shot or lamp assignment. No scale check was applied.")
        }
        return PhotoCompare.Result(report: report, error: result.error, fitted: result.fitted)
    }
}

/// A declared synthetic control. These limits describe the scale estimator
/// recovering injected values, never a tolerance for camera photographs.
private struct PhotoTruth: Decodable {
    let format: String
    let schemaVersion: Int
    let projectSHA256: String
    let scalesByShot: [String: [Double]]

    func check(_ project: Project, manifest: CaptureManifest,
               report: PhotoComparison) throws -> PhotoComparison.SyntheticCheck? {
        guard format == "neurallight.synthetic-scales", schemaVersion == 1,
              manifest.clock.source == "synthetic", manifest.studio.linear == true,
              projectSHA256 == CaptureBundle.sha256(try project.encoded()),
              let lights = project.lights, lights.count == report.layers.count,
              let on = manifest.studio.lampsOn[report.shot],
              let truth = scalesByShot[report.shot], truth.count == report.layers.count,
              report.warnings.isEmpty else { return nil }
        var expected = [String: Double](), errors = [String: Double]()
        var active = Set<String>()
        for (i, layer) in report.layers.enumerated() {
            let value = truth[i]
            let lamps = lights.filter { $0.layer == i }
            guard lamps.count == 1, let lamp = lamps.first else { return nil }
            expected[layer.id] = value
            if value == 0 {
                guard !layer.lit, layer.scale == nil else { return nil }
                continue
            }
            guard (0.0001...10_000).contains(value), layer.lit,
                  let scale = layer.scale, scale.isFinite, scale > 0 else { return nil }
            active.insert(lamp.name)
            errors[layer.id] = abs(scale / value - 1)
        }
        guard active == Set(on), active.count == on.count,
              let peak = errors.values.max(), peak.isFinite else { return nil }
        let gainLimit = 0.01, stopLimit = 0.05
        return .init(expectedScales: expected, relativeScaleErrors: errors,
                     maximumRelativeScaleError: peak, relativeScaleLimit: gainLimit, medianStopLimit: stopLimit,
                     passed: peak < gainLimit && report.medianAbsLog2Error < stopLimit)
    }
}

extension PhotoCompare.Result {
    public func errorImagePNG() throws -> Data { try PhotoCompare.errorPNG(error) }

    /// Save a complete result in a fresh directory. A failed write never exposes
    /// a half-populated report or replaces an earlier comparison.
    public func export(to folder: URL) throws {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: folder.path) else { throw StudioError("Choose a new output folder.") }
        let stage = folder.deletingLastPathComponent().appendingPathComponent(".photo-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: stage) }
        try Data(PhotoCommand.json(report).utf8).write(to: stage.appendingPathComponent("report.json"))
        try error.encoded().write(to: stage.appendingPathComponent("error.f32"))
        try fitted.encoded().write(to: stage.appendingPathComponent("render.f32"))
        try errorImagePNG().write(to: stage.appendingPathComponent("error.png"))
        try fm.moveItem(at: stage, to: folder)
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
        try copy(checked: CaptureBundle(url: source), besideProject: project)
    }

    /// Use the snapshot that determined the project's role, even if Files replaces the source.
    public static func copy(checked bundle: CaptureBundle, besideProject project: URL) throws -> CaptureBundle {
        guard project.pathExtension == Studio.projectExtension else { throw StudioError("Choose a \(Studio.name) project.") }
        var name = bundle.url.deletingPathExtension().lastPathComponent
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
        let copied = try copy(checked:checked,besideProject:project)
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
        var rows: [(String,Double,String,String)] = [
            ("light.photo.medianAbsLog2",report.medianAbsLog2Error,"stops","lower"),
            ("light.photo.withinOneStop",report.shareWithinOneStop,"fraction","higher"),
            ("light.photo.pixels",Double(report.pixels),"pixels","higher")]
        if let check = report.calibration {
            rows.append(("light.photo.maxRelativeScaleError",check.maximumRelativeScaleError,"fraction","lower"))
        }
        let item = report.calibration == nil ? "light-reference" : "synthetic-" + report.shot
        return try rows.map { name,value,unit,better in
            let record = StudioBench.Record(runID:runID,format:"studio.bench",schemaVersion:1,tool:Studio.cli,toolVersion:Studio.version,
                gitCommit:commit,dirty:dirty,date:stamp,machine:machine,gate:"photo-compare",metric:name,value:value,
                unit:unit,better:better,item:item,threshold:nil,seed:0,hash:nil)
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
