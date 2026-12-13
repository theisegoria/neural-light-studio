import Foundation
import LightRuntime
import simd

public struct Measurement: Sendable, Identifiable, Codable {
    public var id: String
    public var bytes: Int
    public var heldOut: Double?
    public var boundary: Double?
    public var microseconds: Double
}
public struct Comparison: Sendable {
    public let surfaces: [Mesh]
    public let results: [Measurement]
    public let extent: Float
    public let count: Int
    public let boundaryCount: Int
    public let sceneTriangles: Int
}

extension Engine {
    public static func byteCount(_ p: Project) -> Int {
        64 + Int(nl_grid_bytes(1 << Int(p["level"]))) + 4 * Int(nl_weights(UInt32(p["layers"])))
    }

    static func decoderDirectory() throws -> URL {
        let command = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath()
        let folders = [Bundle.main.resourceURL?.appendingPathComponent("Runtime"),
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
                                  progress: @escaping @Sendable (Int,Float)->Void) throws -> Comparison {
        let b = try bake(p,retrain:retrain,progress:progress)
        let gains = gains(p)
        let reference = cpuReference
            ? try CPUReference.sample(b.scene,b.patches,rays:Int(p["rays"]),layers:gains.count)
            : b.rows
        let exposure = exp2(Float(p["exposure"]))
        let count = b.patches.count
        var grids = [[V3]]()
        var results = [Measurement]()
        let methods = ["Reference","Neural field","SH order 2","SH 2 + visibility","SH order 1"]
        let sizes = [0,b.field.bytes.count,64+b.probes.usedBytes,64+b.visible.usedBytes,64+b.firstOrder.usedBytes]
        let held = b.validation.sorted()
        let boundary = held.filter { i in
            let c = b.patches[i].center
            return min(simd_reduce_min(c),1-simd_reduce_max(c)) < 0.04
        }
        for method in methods.indices {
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
                case 2: value = b.probes.decode(f.center,f.normal,gains)
                case 3: value = b.visible.decode(f.center,f.normal,gains)
                default: value = b.firstOrder.decode(f.center,f.normal,gains)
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
                results.append(Measurement(id: methods[method],bytes:sizes[method],heldOut:metric(held),
                    boundary:metric(boundary),microseconds:elapsed))
            }
            grids.append(rgb)
        }
        var meshes = Array(repeating: Mesh(), count: 6)
        for (i,f) in b.patches.enumerated() {
            for j in meshes.indices {
                let color: V3
                if j == 5 {
                    let diff = simd_length(grids[0][i]-grids[1][i])
                    color = V3(min(1,diff*5),min(1,diff),max(0,0.25-diff))
                } else {
                    let light = (grids[j][i]*exposure+0.032)*f.color
                    color = light/(1+light)
                }
                meshes[j].triangle((f.a-0.5)*1.86,(f.b-0.5)*1.86,(f.c-0.5)*1.86,color)
            }
        }
        if mark {
            for i in boundary.prefix(1024) {
                let f = b.patches[i], center = (f.center-0.5)*1.86 + f.normal*0.003
                for j in meshes.indices {
                    meshes[j].line(center-V3(0.008,0,0),center+V3(0.008,0,0),V3(1,0.38,0.05),width:0.009)
                }
            }
        }
        return Comparison(surfaces:meshes,results:results,extent:b.scene.extent,count:count,
                          boundaryCount:boundary.count,sceneTriangles:b.scene.surfaces.count)
    }
}
