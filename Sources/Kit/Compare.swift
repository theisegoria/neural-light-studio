import Foundation
import LightRuntime
import simd

// StudioKit is statically linked into the app, CLI or XCTest bundle. Resolve
// resources from that image even when the process itself is Xcode's test host.
private final class DecoderResources: NSObject {}

public struct Measurement: Sendable, Identifiable, Codable {
    public var id: String
    public var bytes: Int
    public var heldOut: Double?
    public var boundary: Double?
    public var microseconds: Double
    public var leakSet: Double?
    public var meanExcessLuminance: Double?
    public var probeDimensions: [Int]?
    public var binary32: Int?
    public var binary16: Int?
    public var gpu: DecodeProfile?
}
public struct Comparison: Sendable {
    /// A preview may stay on screen while a newer measurement runs. Only a
    /// completed comparison of the active inputs can supply an export.
    struct Request: Equatable, Sendable {
        let project: Project
        let mark, cpuReference, profileGPU: Bool
    }
    var request: Request? = nil

    public func matches(_ project: Project, mark: Bool, cpuReference: Bool, profileGPU: Bool) -> Bool {
        request == Request(project: project, mark: mark, cpuReference: cpuReference, profileGPU: profileGPU)
    }

    public let surfaces: [Mesh]
    public let results: [Measurement]
    public let extent: Float
    public let count: Int
    public let boundaryCount: Int
    public let sceneTriangles: Int
    var package: ProbePackage? = nil
    public internal(set) var wallSamples: [WallSample] = []
    public internal(set) var heldOutCount = 0
    public internal(set) var referenceTracer = "Metal"
}

extension Engine {
    /// Absolute RGB distance in the unexposed, untextured irradiance samples.
    static func errorColor(_ distance: Float) -> V3 {
        V3(min(1, distance * 5), min(1, distance), max(0, 0.25 - distance))
    }

    public static func byteCount(_ p: Project) -> Int {
        64 + Int(nl_grid_bytes(1 << Int(p["level"]))) + 4 * Int(nl_weights(UInt32(p["layers"])))
    }

    static func decoderDirectory() throws -> URL {
        let command = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath()
        let folders = [Bundle(for: DecoderResources.self).resourceURL?.appendingPathComponent("Runtime"),
                       Bundle.main.resourceURL?.appendingPathComponent("Runtime"),
                       command.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/Runtime"),
                       command.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Runtime"),
                       URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Runtime")]
        guard let source = folders.compactMap({$0}).first(where: {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent("nlight_decoder.h").path) &&
            FileManager.default.fileExists(atPath: $0.appendingPathComponent("nlight_decode.metal").path)
        }) else { throw StudioError("Run this command from the source checkout or use the app's Export workspace.") }
        return source
    }

    public static func exportDecoders(to folder: URL) throws {
        let source = try decoderDirectory()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for file in ["nlight_decoder.h","nlight_decode.metal"] {
            try FileManager.default.copyItem(at: source.appendingPathComponent(file), to: folder.appendingPathComponent(file))
        }
    }

    public static func scenePreview(_ p: Project, coverage: Bool, cpuReference: Bool = false) throws -> Comparison {
        let scene = try BakeScene(p), faces = try scene.patches()
        var rows = [Float]()
        if coverage {
            rows = cpuReference
                ? try CPUReference.sample(scene,faces,rays:Int(p["rays"]),layers:Int(p["layers"]))
                : try Sampler.run(scene,faces,rays:Int(p["rays"]),layers:Int(p["layers"]))
        }
        var mesh = Mesh()
        for (i,f) in faces.enumerated() {
            let energy = coverage ? rows[i*(6+3*Int(p["layers"]))+6] : 0
            let color = coverage ? V3(min(1,2*energy),0.15+energy*0.6,0.2) : f.color
            mesh.triangle((f.a-0.5)*1.86,(f.b-0.5)*1.86,(f.c-0.5)*1.86,color)
        }
        return Comparison(surfaces:[mesh],results:[],extent:scene.extent,count:faces.count,
                          boundaryCount:0,sceneTriangles:scene.surfaces.count)
    }

    public static func comparison(_ p: Project, retrain: Bool, mark: Bool, cpuReference: Bool = false,
                                  profileGPU: Bool = false, render: Bool = true,
                                  progress: @escaping @Sendable (Int,Float)->Void,
                                  began: () -> Void = {}) throws -> Comparison {
        let b = try bake(p,retrain:retrain,progress:progress,began:began)
        let gains = gains(p)
        let reference: [Float]
        if cpuReference {
            reference = try b.comparisons.cpuReference {
                try CPUReference.sample(b.scene,b.patches,rays:Int(p["rays"]),layers:gains.count)
            }
        } else {
            reference = b.rows
        }
        let exposure = exp2(Float(p["exposure"]))
        let count = b.patches.count
        var grids = [[V3]]()
        var results = [Measurement]()
        let methods = ["Reference","Neural field","SH order 2","SH 2 + visibility","SH order 1"]
        let study = try b.comparisons.get(b)
        let held = study.held, boundary = study.boundary
        let walls = study.walls.map(\.index)
        let shader = try profileGPU ? String(contentsOf: decoderDirectory().appendingPathComponent("nlight_decode.metal"),encoding:.utf8) : nil
        for method in methods.indices {
            let probe = method>1 ? study.packed[method-2] : nil
            var rgb = [V3]()
            rgb.reserveCapacity(count)
            let start = DispatchTime.now().uptimeNanoseconds
            for (i, f) in b.patches.enumerated() {
                if i % 512 == 0 { try Task.checkCancellation() }
                let value: V3
                switch method {
                case 0:
                    var sum = V3.zero
                    for j in gains.indices {
                        let k = i*(6+3*gains.count)+6+3*j
                        sum += V3(reference[k],reference[k+1],reference[k+2])*gains[j]
                    }
                    value = sum
                case 1: value = b.field.decode(b.scene.origin+f.center*b.scene.extent,f.normal,gains)
                default:
                    guard let probe else { throw StudioError("Missing comparison grid.") }
                    value = probe.decode(b.scene.origin+f.center*b.scene.extent,f.normal,gains)
                }
                rgb.append(value)
            }
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds-start)/1000
            func metric(_ indices: [Int]) -> Double? {
                var num = 0.0, den = 0.0
                for i in indices {
                    num += Double(simd_length_squared(rgb[i]-grids[0][i]))
                    den += Double(simd_length_squared(grids[0][i]))
                }
                return den > 1e-12 ? num/den : nil
            }
            if method != 0 {
                let excess = walls.reduce(0.0) { sum,i in
                    sum + Double(max(0,simd_dot(rgb[i]-grids[0][i],V3(0.2126,0.7152,0.0722))))
                }
                let gpu = try shader.map { try DecodeProfile.measure(b,gains:gains,shader:$0,probe:probe) }
                results.append(Measurement(id:methods[method],bytes:probe?.bytes.count ?? b.field.bytes.count,
                    heldOut:metric(held),boundary:metric(boundary),microseconds:elapsed,leakSet:metric(walls),
                    meanExcessLuminance:walls.isEmpty ? nil:excess/Double(walls.count),
                    probeDimensions:probe?.dimensions,binary32:probe?.floatCount,binary16:probe?.halfCount,gpu:gpu))
            }
            grids.append(rgb)
        }
        var meshes = Array(repeating: Mesh(), count: render ? 6:0)
        for (i,f) in b.patches.enumerated() {
            for j in meshes.indices {
                let color: V3
                if j == 5 {
                    let diff = simd_length(grids[0][i]-grids[1][i])
                    color = errorColor(diff)
                } else {
                    let light = (grids[j][i]*exposure+0.032)*f.color
                    color = light/(1+light)
                }
                meshes[j].triangle((f.a-0.5)*1.86,(f.b-0.5)*1.86,(f.c-0.5)*1.86,color)
            }
        }
        if mark && render {
            for i in walls {
                let f = b.patches[i], center = (f.center-0.5)*1.86 + f.normal*0.003
                let tangent = simd_normalize(simd_cross(f.normal,abs(f.normal.y)<0.9 ? V3(0,1,0):V3(1,0,0)))*0.008
                for j in meshes.indices {
                    meshes[j].line(center-tangent,center+tangent,V3(1,0.38,0.05),width:0.009)
                }
            }
        }
        let report = ProbeReport(referenceTracer:cpuReference ? "CPU":"Metal",sampleCount:count,heldOutCount:held.count,
            boundaryCount:boundary.count,leakSetCount:walls.count,finestCells:1 << Int(p["level"]),gains:gains,
            fileNames:["Field.nlight","Order2.nprobe","Visibility.nprobe","Order1.nprobe"],
            methods:results,wallSamples:study.walls)
        let artifact = ProbePackage(study:report,files:[b.field.bytes]+study.packed.map(\.bytes))
        let request = Comparison.Request(project:p,mark:mark,cpuReference:cpuReference,profileGPU:profileGPU)
        return Comparison(request:request,surfaces:meshes,results:results,extent:b.scene.extent,count:count,
                          boundaryCount:boundary.count,sceneTriangles:b.scene.surfaces.count,package:artifact,
                          wallSamples:study.walls,heldOutCount:held.count,referenceTracer:cpuReference ? "CPU":"Metal")
    }
}
