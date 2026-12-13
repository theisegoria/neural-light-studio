import Foundation
import simd

/// A bounded experiment with fixed receiver points. Every pose retraces the leaf.
struct DoorStudy: Codable, Sendable {
    struct Region: Codable, Sendable, Equatable {
        let count: Int
        let lowerCell: [Int]
        let upperCellExclusive: [Int]
    }

    struct Observation: Codable, Sendable {
        let degrees: Double
        let cpuMilliseconds: Double
        let meanWarmRGBLeft: [Double]
        let blendedEndpoints: ReferenceError
        let closedOnly: ReferenceError
    }

    let heldOutCount: Int
    let layers: Int
    let rays: Int
    let resolution: Int
    let threshold: Double
    let nearBlackFloor: Double
    let changedEndpoints: Region?
    let observations: [Observation]

    /// The threshold is local to each receiver. The floor keeps black-to-black
    /// noise from claiming the entire domain. Cell bounds are half-open.
    static func region(points: [V3], closed: [V3], open: [V3], resolution: Int) -> Region? {
        precondition(points.count == closed.count && points.count == open.count && resolution > 0)
        var lower = [Int](repeating: resolution, count: 3)
        var upper = [Int](repeating: 0, count: 3)
        var changed = 0
        for i in points.indices {
            let delta = simd_length(open[i]-closed[i])
            guard delta > 0.02 * max(0.001, simd_length(closed[i])) else { continue }
            changed += 1
            for k in 0..<3 {
                let cell = min(resolution-1,max(0,Int(floor(points[i][k]*Float(resolution)))))
                lower[k] = min(lower[k],cell)
                upper[k] = max(upper[k],cell+1)
            }
        }
        guard changed > 0 else { return nil }
        return Region(count:changed,lowerCell:lower,upperCellExclusive:upper)
    }

    // Start with the five fixed architectural panels of the sample room. Exclude
    // the two boxes so the leaf can swing without clipping the static geometry.
    static func room() throws -> BakeScene {
        var scene = try BakeScene(Project())
        scene.surfaces = Array(scene.surfaces.prefix(10))
        return scene
    }

    static func variant(_ room: BakeScene, degrees: Double) throws -> BakeScene {
        guard (0...90).contains(degrees) else { throw StudioError("Use a door angle from 0 to 90 degrees.") }
        var scene = room
        func panel(_ origin: V3, _ width: V3, _ height: Float, _ color: V3) throws {
            let v = V3(0,height,0)
            scene.surfaces.append(try Triangle(origin,origin+width,origin+width+v,color))
            scene.surfaces.append(try Triangle(origin,origin+width+v,origin+v,color))
        }
        let plaster = V3(repeating:0.78)
        try panel([0.5,0,0],[0,0,0.3],1,plaster)
        try panel([0.5,0,0.7],[0,0,0.3],1,plaster)
        try panel([0.5,0.82,0.3],[0,0,0.4],0.18,plaster)
        let a = degrees*Double.pi/180
        try panel([0.5,0,0.3],[0.4*Float(sin(a)),0,0.4*Float(cos(a))],0.82,[0.44,0.305,0.21])
        return scene
    }

    static func run(_ project: Project) throws -> Self {
        guard project.input == nil, project.lights == nil else {
            throw StudioError("Door study uses the built-in room and lamps. Choose the sample project.")
        }
        let room = try room(), queries = try room.patches()
        let held = queries.indices.filter { $0 % 7 == 3 }
        let points = held.map { queries[$0].center }
        let weights = Engine.gains(project), rays = Int(project["rays"]), layers = weights.count
        let side = 1 << Int(project["level"])
        let angles = [0.0,22.5,45,67.5,90]
        var mixed = [[V3]](), warm = [V3](), timings = [Double]()
        for angle in angles {
            let scene = try variant(room,degrees:angle)
            let start = DispatchTime.now().uptimeNanoseconds
            let raw = try CPUReference.sample(scene,queries,rays:rays,layers:layers,indices:held)
            timings.append(Double(DispatchTime.now().uptimeNanoseconds-start)/1e6)
            mixed.append(held.indices.map { CPUReference.mixed(raw,row:$0,gains:weights) })
            var sum = V3.zero, count = 0
            for i in points.indices where points[i].x < 0.5 {
                sum += CPUReference.layer(raw,row:i,count:layers,light:0) * weights[0]
                count += 1
            }
            warm.append(sum/Float(count))
        }
        let closed = mixed[0], open = mixed[angles.count-1]
        var observations: [Observation] = []
        for i in angles.indices {
            let weight = Float(angles[i]/90)
            let blend = closed.indices.map { closed[$0]*(1-weight) + open[$0]*weight }
            let rgb = warm[i]
            observations.append(Observation(degrees:angles[i],cpuMilliseconds:timings[i],
                meanWarmRGBLeft:[Double(rgb.x),Double(rgb.y),Double(rgb.z)],
                blendedEndpoints:ReferenceError(blend,reference:mixed[i]),
                closedOnly:ReferenceError(closed,reference:mixed[i])))
        }
        return Self(heldOutCount:held.count,layers:layers,rays:rays,resolution:side,
                    threshold:0.02,nearBlackFloor:0.001,
                    changedEndpoints:region(points:points,closed:closed,open:open,resolution:side),
                    observations:observations)
    }
}
