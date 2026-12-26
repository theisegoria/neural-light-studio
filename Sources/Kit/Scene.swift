import Foundation
import simd

typealias V3 = SIMD3<Float>
struct Triangle: Sendable {
    var a,b,c,color: V3
    let node: Int
    init(_ a: V3, _ b: V3, _ c: V3, _ color: V3, node: Int = -1) throws {
        self.node = node
        self.a = a; self.b = b; self.c = c; self.color = color
        guard [a,b,c].allSatisfy({ simd_length_squared($0) < 1e14 }) else { throw StudioError("Invalid scene coordinates.") }
    }
    var center: V3 { (a+b+c)/3 }
    fileprivate var areaVector: V3 { simd_cross(b-a,c-a) }
    var normal: V3 { simd_normalize(areaVector) }

    /// Match the reference tracer's minimum squared cross product in bake
    /// space. Rounding must not collapse a receiver or reverse its hemisphere.
    fileprivate func canSample(facing original: V3) -> Bool {
        let area = areaVector
        return simd_length_squared(area) >= 1e-30 && simd_dot(area,original) > 0
    }
}

struct BakeScene: Sendable {
    var surfaces: [Triangle]
    let origin: V3
    let extent: Float
    /// Explicit lights in bake-cube units. Nil selects the built-in ring.
    var lights: [RigLight]?

    init(_ project: Project) throws {
        var faces = try project.input.map(GLTF.read) ?? Self.room(Float(project["height"]))
        faces.removeAll { simd_length_squared($0.areaVector) < 1e-16 }
        guard !faces.isEmpty else { throw StudioError("No nondegenerate triangles in scene.") }
        var lo = faces[0].a, hi = lo
        for f in faces {
            lo = simd_min(lo,simd_min(f.a,simd_min(f.b,f.c)))
            hi = simd_max(hi,simd_max(f.a,simd_max(f.b,f.c)))
        }
        let s = simd_reduce_max(hi-lo)
        guard s.isFinite, s>0 else { throw StudioError("Empty scene bounds.") }
        let o = (hi+lo)/2 - V3(repeating: s/2)
        origin = o; extent = s
        lights = try RigLight.normalized(project,origin:o,extent:s)
        surfaces = try faces.compactMap { face in
            let normalized = try Triangle((face.a-o)/s,(face.b-o)/s,(face.c-o)/s,face.color,node:face.node)
            return normalized.canSample(facing:face.areaVector) ? normalized : nil
        }
        guard !surfaces.isEmpty else { throw StudioError("No usable triangles remain at this scene scale. Bake a smaller region.") }
    }

    static func room(_ height: Float) throws -> [Triangle] {
        var faces: [Triangle] = []
        let white = V3(repeating: 0.78)
        func patch(_ start: V3, _ u: V3, _ v: V3, _ color: V3) throws {
            faces.append(try Triangle(start,start+u,start+u+v,color))
            faces.append(try Triangle(start,start+u+v,start+v,color))
        }
        let x = V3(2,0,0), y = V3(0,2,0), z = V3(0,0,2)
        try patch(.zero,z,x,white)
        try patch(.zero,x,y,white)
        try patch(.zero,y,z,V3(0.84,0.16,0.09))
        try patch(x,z,y,V3(0.07,0.55,0.43))
        try patch(y,x,z,white)
        func block(_ o: V3, _ side: Float, _ h: Float) throws {
            let a = x*side/2, b = y*h/2, c = z*side/2
            try patch(o+b,c,a,white)
            try patch(o+c,a,b,white)
            try patch(o,b,a,white)
            try patch(o,c,b,white)
            try patch(o+a,b,c,white)
        }
        try block(V3(0.27,0,0.3),0.57,height)
        try block(V3(1.17,0,0.91),0.55,0.62)
        return faces
    }

    /// Subdivide the display mesh separately from the ray tracing acceleration structure.
    func patches() throws -> [Triangle] {
        var result: [Triangle] = []
        let pieces = surfaces.count < 100 ? 14 : (surfaces.count < 2000 ? 3 : 1)
        let stride = max(1,(surfaces.count+64999)/65000)
        for k in Swift.stride(from: 0, to: surfaces.count, by: stride) {
            let f = surfaces[k]
            if pieces == 1 { result.append(f); continue }
            let start = result.count
            let u = (f.b-f.a)/Float(pieces), v = (f.c-f.a)/Float(pieces)
            for i in 0..<pieces {
                for j in 0..<(pieces-i) {
                    let p = f.a+u*Float(i)+v*Float(j)
                    result.append(try Triangle(p,p+u,p+v,f.color,node:f.node))
                    if i+j+1 < pieces { result.append(try Triangle(p+u,p+u+v,p+v,f.color,node:f.node)) }
                }
            }
            // In a large scene the original face can be representable even
            // when a subdivided edge is smaller than one Float32 increment.
            // Keep one receiver for that whole face instead of leaving holes.
            let area = f.areaVector
            if result[start...].contains(where: { !$0.canSample(facing:area) }) {
                result.removeSubrange(start...)
                result.append(f)
            }
        }
        return result
    }
}

/// The escape index skips an entire subtree on a miss. No per-ray stack is needed.
struct BVH {
    struct Node { var lo,hi: V3; var first,count,escape,pad: UInt32 }
    var nodes: [Node] = []
    var faces: [Triangle] = []

    mutating func build(_ input: [Triangle]) {
        var lo = input[0].a, hi = lo
        for f in input {
            lo = min3(lo, f); hi = max3(hi, f)
        }
        let index = nodes.count
        nodes.append(Node(lo: lo-0.00001,hi: hi+0.00001,first: UInt32(faces.count),count: 0,escape: 0,pad: 0))
        if input.count <= 6 {
            nodes[index].count = UInt32(input.count)
            faces += input
        } else {
            let d = hi-lo
            let axis = d.x > d.y ? (d.x > d.z ? 0:2) : (d.y > d.z ? 1:2)
            let sorted = input.sorted { $0.center[axis] < $1.center[axis] }
            build(Array(sorted.prefix(input.count/2)))
            build(Array(sorted.dropFirst(input.count/2)))
        }
        nodes[index].escape = UInt32(nodes.count)
    }
    private func min3(_ p: V3, _ f: Triangle) -> V3 { simd_min(p,simd_min(f.a,simd_min(f.b,f.c))) }
    private func max3(_ p: V3, _ f: Triangle) -> V3 { simd_max(p,simd_max(f.a,simd_max(f.b,f.c))) }
}
