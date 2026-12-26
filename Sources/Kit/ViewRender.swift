import Baker
import CompanionFormat
import Foundation
import simd

/// Camera and shadow rays against the bake scene, in bake-cube units.
struct SceneTracer: Sendable {
    private var tree = BVH()

    init(_ scene: BakeScene) { tree.build(scene.surfaces) }

    private static func slab(_ lo: V3, _ hi: V3, _ origin: V3, _ inverse: V3, _ limit: Float) -> Bool {
        let a = (lo-origin)*inverse, b = (hi-origin)*inverse
        let near = simd_reduce_max(simd_min(a,b)), far = simd_reduce_min(simd_max(a,b))
        return far >= max(near,0) && near <= limit
    }

    private static func distance(_ f: Triangle, _ origin: V3, _ direction: V3) -> Float? {
        let u = f.b-f.a, v = f.c-f.a, p = simd_cross(direction,v)
        let det = simd_dot(u,p)
        guard abs(det) > 1e-12 else { return nil }
        let s = origin-f.a, x = simd_dot(s,p)/det
        guard x >= -1e-6, x <= 1+1e-6 else { return nil }
        let q = simd_cross(s,u), y = simd_dot(direction,q)/det
        guard y >= -1e-6, x+y <= 1+1e-6 else { return nil }
        let t = simd_dot(v,q)/det
        return t > 1e-6 ? t : nil
    }

    /// The nearest surface along a ray, or nil. With `any`, the first hit ends the search.
    func hit(_ origin: V3, _ direction: V3, limit: Float, any: Bool = false) -> (t: Float, face: Triangle)? {
        // A zero component gives an infinite inverse, which the slab test handles.
        let inverse = V3(1/direction.x,1/direction.y,1/direction.z)
        var best = limit, found: Triangle?
        var i = 0
        while i < tree.nodes.count {
            let node = tree.nodes[i]
            guard Self.slab(node.lo,node.hi,origin,inverse,best) else { i = Int(node.escape); continue }
            for k in Int(node.first)..<Int(node.first+node.count) {
                if let t = Self.distance(tree.faces[k],origin,direction), t < best {
                    best = t; found = tree.faces[k]
                    if any { return (t,tree.faces[k]) }
                }
            }
            i += 1
        }
        return found.map { (best,$0) }
    }
}

/// Linear radiance seen by one camera, kept per light layer so a photo can be fitted to it.
public struct ViewRender: Sendable {
    public let width, height, layers: Int
    /// One entry per pixel: whether its camera ray hit the scene.
    public let hit: [Bool]
    /// `[layer][pixel]`: base colour × (indirect light + direct light when asked), at gain 1.
    public let radiance: [[SIMD3<Float>]]

    /// The layers mixed with one multiplier each. Rays that left the scene are flagged empty.
    public func image(gains: [Float]) throws -> RadianceImage {
        guard gains.count == layers else { throw StudioError("Supply one gain per light layer.") }
        var image = try RadianceImage(width:width,height:height)
        for i in hit.indices {
            guard hit[i] else { image.set(i % width,i/width,.zero,flag:RadianceImage.Flag.empty); continue }
            var rgb = V3.zero
            for k in 0..<layers { rgb += radiance[k][i]*gains[k] }
            guard rgb.x.isFinite, rgb.y.isFinite, rgb.z.isFinite else {
                throw StudioError("The mixed radiance is not finite. Check the light gains and field.")
            }
            image.set(i % width,i/width,rgb)
        }
        return image
    }
}

extension Engine {
    /// Camera and room frames are rigid, right-handed transforms in metres.
    /// Allow float roundoff from tracking and registration, but no reflections,
    /// scale, shear or row-major translations in the homogeneous row.
    private static func isRigidFrame(_ frame: simd_float4x4) -> Bool {
        let (a,b,c,t) = frame.columns
        let x = V3(a.x,a.y,a.z), y = V3(b.x,b.y,b.z), z = V3(c.x,c.y,c.z)
        let tolerance: Float = 1e-3
        return abs(a.w) < 1e-5 && abs(b.w) < 1e-5 && abs(c.w) < 1e-5 && abs(t.w - 1) < 1e-5
            && t.x.isFinite && t.y.isFinite && t.z.isFinite
            && abs(simd_length_squared(x) - 1) < tolerance && abs(simd_length_squared(y) - 1) < tolerance
            && abs(simd_length_squared(z) - 1) < tolerance
            && abs(simd_dot(x,y)) < tolerance && abs(simd_dot(y,z)) < tolerance && abs(simd_dot(z,x)) < tolerance
            && simd_dot(simd_cross(x,y),z) > 0
    }

    /// Renders the project's bake from a camera. Indirect light comes from the CPU
    /// reference tracer, or from an exported field when `field` is given. `direct`
    /// adds each light's direct term with one shadow ray, using the falloff, cone
    /// and layer assignment of the bake, so the image is comparable to a photo.
    /// Surfaces are matte: radiance is base colour × light.
    ///
    /// `alignment` maps the camera's frame to the project's when they differ.
    public static func renderView(_ project: Project, camera: ShotCamera, direct: Bool, field: Data? = nil,
                                  alignment: simd_float4x4? = nil) throws -> ViewRender {
        try camera.validate()
        // A room registration moves an existing pose into the scene. It cannot
        // recover a camera position from the identity placeholder on an untracked shot.
        let source = camera.poseSource.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !source.isEmpty, source.lowercased() != "none" else {
            throw StudioError(String(localized: "This camera file records no pose, so there is no view to render."))
        }
        var pose = simd_float4x4(columns:(SIMD4(camera.pose[0],camera.pose[1],camera.pose[2],camera.pose[3]),
                                          SIMD4(camera.pose[4],camera.pose[5],camera.pose[6],camera.pose[7]),
                                          SIMD4(camera.pose[8],camera.pose[9],camera.pose[10],camera.pose[11]),
                                          SIMD4(camera.pose[12],camera.pose[13],camera.pose[14],camera.pose[15])))
        guard isRigidFrame(pose), alignment.map(isRigidFrame) ?? true else {
            throw StudioError(String(localized: "The camera pose and alignment must use only rotation and translation in metres."))
        }
        if let alignment { pose = alignment*pose }
        guard let rays = Int(exactly:project["rays"]), let layers = Int(exactly:project["layers"]),
              (1...256).contains(rays), (1...32).contains(layers) else {
            throw StudioError("Use an integer ray budget and 1–32 light layers.")
        }
        let width = camera.imageSize[0], height = camera.imageSize[1]
        guard width*height <= 4_000_000 else { throw StudioError("Render at most four million pixels. Use --width.") }
        // Validate the supplied field even if every ray misses the scene.
        let model = try field.map { try Field($0) }
        if let model, model.layers != layers {
            throw StudioError("The field has \(model.layers) layers and the project has \(layers).")
        }
        let scene = try BakeScene(project), tracer = SceneTracer(scene)
        let eye = (V3(pose.columns.3.x,pose.columns.3.y,pose.columns.3.z)-scene.origin)/scene.extent
        guard eye.x.isFinite, eye.y.isFinite, eye.z.isFinite else {
            throw StudioError(String(localized: "The aligned camera position is outside the supported range."))
        }
        let fx = camera.intrinsics[0], fy = camera.intrinsics[1], cx = camera.intrinsics[2], cy = camera.intrinsics[3]

        var hit = [Bool](repeating:false,count:width*height)
        var pixels = [Int](), queries = [Float](), colors = [V3](), points = [V3](), normals = [V3]()
        for y in 0..<height {
            if y.isMultiple(of:32) { try Task.checkCancellation() }
            for x in 0..<width {
                // The camera looks along −Z with +Y up. Pixel rows run downward.
                let local = SIMD4((Float(x)+0.5-cx)/fx,-(Float(y)+0.5-cy)/fy,-1,0)
                let world = pose*local
                let length = simd_length(V3(world.x,world.y,world.z))
                guard length.isFinite, length > 0 else { throw StudioError("The camera pose is not a usable transform.") }
                let direction = V3(world.x,world.y,world.z)/length
                guard let found = tracer.hit(eye,direction,limit:1e6) else { continue }
                var normal = found.face.normal
                if simd_dot(normal,direction) > 0 { normal = -normal }
                let point = eye+direction*found.t
                hit[y*width+x] = true
                pixels.append(y*width+x)
                points.append(point); normals.append(normal); colors.append(found.face.color)
                if model == nil {
                    queries.append(contentsOf:[point.x,point.y,point.z,normal.x,normal.y,normal.z])
                }
            }
        }
        var radiance = [[V3]](repeating:[V3](repeating:.zero,count:width*height),count:layers)
        guard !pixels.isEmpty else { return ViewRender(width:width,height:height,layers:layers,hit:hit,radiance:radiance) }

        if let model {
            // The final network layer already predicts every lamp at this hit.
            var values = [Float](repeating:0,count:3*layers)
            for (j,pixel) in pixels.enumerated() {
                if j.isMultiple(of: 1024) { try Task.checkCancellation() }
                model.decodeLayers(scene.origin+points[j]*scene.extent,normals[j],into:&values)
                for k in 0..<layers {
                    let i = 3*k
                    let rgb = V3(values[i],values[i+1],values[i+2])
                    guard rgb.x.isFinite, rgb.y.isFinite, rgb.z.isFinite else {
                        throw StudioError("The neural field produced non-finite radiance.")
                    }
                    radiance[k][pixel] = rgb
                }
            }
        } else {
            var geometry = [Float]()
            geometry.reserveCapacity(12*scene.surfaces.count)
            for face in scene.surfaces {
                for p in [face.a,face.b,face.c,face.color] { geometry.append(contentsOf:[p.x,p.y,p.z]) }
            }
            guard let faceCount = Int32(exactly:scene.surfaces.count), let rowCount = Int32(exactly:pixels.count) else {
                throw StudioError("The scene or the view is too large for the CPU reference.")
            }
            let ids = pixels.map { UInt32($0) }
            let rig = try scene.lights.map { try RigLight.packed($0,layers:layers) }
            var rows = [Float](repeating:0,count:pixels.count*(6+3*layers))
            let status = nl_trace_reference_rig(geometry,faceCount,queries,ids,rowCount,Int32(rays),Int32(layers),
                                                rig,Int32((rig?.count ?? 0)/RigLight.packedStride),&rows) {
                Task.isCancelled ? 1 : 0
            }
            try Task.checkCancellation()
            guard status == 1, rows.allSatisfy(\.isFinite) else { throw StudioError("CPU reference tracing failed for this view.") }
            for k in 0..<layers {
                for (j,pixel) in pixels.enumerated() { radiance[k][pixel] = CPUReference.layer(rows,row:j,count:layers,light:k) }
            }
        }

        if direct {
            let lights = scene.lights ?? RigLight.ring(layers)
            for (j,pixel) in pixels.enumerated() {
                let origin = points[j]+normals[j]*0.0001
                for light in lights {
                    var toLight: V3, weight: Float, reach: Float
                    if light.kind == 2 {
                        toLight = -light.direction
                        let cosine = min(1,simd_dot(normals[j],toLight))
                        guard cosine > 0 else { continue }
                        weight = 0.34*cosine; reach = 10
                    } else {
                        let delta = light.position-points[j]
                        let d = max(0.001,simd_length(delta))
                        toLight = delta/d
                        let cosine = min(1,simd_dot(normals[j],toLight))
                        guard cosine > 0 else { continue }
                        weight = 0.34*cosine/(0.08+d*d)
                        if light.kind == 1 {
                            let cone = min(1,max(0,-simd_dot(light.direction,toLight)*light.cone.x+light.cone.y))
                            guard cone > 0 else { continue }
                            weight *= cone*cone
                        }
                        reach = d-0.0002
                    }
                    if tracer.hit(origin,toLight,limit:reach,any:true) != nil { continue }
                    radiance[light.layer][pixel] += light.color*weight
                }
            }
        }
        for k in 0..<layers {
            for (j,pixel) in pixels.enumerated() { radiance[k][pixel] *= colors[j] }
        }
        return ViewRender(width:width,height:height,layers:layers,hit:hit,radiance:radiance)
    }
}

/// A rotation and translation that moves points picked in a capture onto the
/// same points picked in a room model. No scale: both are in metres.
public enum RigidAlignment {
    public struct Pair: Codable, Sendable {
        public var capture, room: [Float]
        public init(capture: [Float], room: [Float]) { self.capture = capture; self.room = room }
    }
    public struct File: Codable, Sendable {
        public var pairs: [Pair]
        public init(pairs: [Pair]) { self.pairs = pairs }
    }

    /// Horn's closed form: the rotation is the top eigenvector of a 4 × 4 matrix
    /// built from the point correlations. Returns the transform and the RMS distance left.
    public static func fit(_ pairs: [Pair]) throws -> (transform: simd_float4x4, rmsMeters: Float) {
        guard pairs.count >= 3, pairs.allSatisfy({ $0.capture.count == 3 && $0.room.count == 3
            && ($0.capture+$0.room).allSatisfy(\.isFinite) }) else {
            throw StudioError("Alignment needs three or more point pairs, each with x, y and z in metres.")
        }
        let from = pairs.map { SIMD3<Double>(Double($0.capture[0]),Double($0.capture[1]),Double($0.capture[2])) }
        let to = pairs.map { SIMD3<Double>(Double($0.room[0]),Double($0.room[1]),Double($0.room[2])) }
        let count = Double(pairs.count)
        let a = from.reduce(.zero,+)/count, b = to.reduce(.zero,+)/count
        var s = [[Double]](repeating:[0,0,0],count:3)
        for i in pairs.indices {
            let p = from[i]-a, q = to[i]-b
            for r in 0..<3 { for c in 0..<3 { s[r][c] += p[r]*q[c] } }
        }
        var n: [[Double]] = [
            [s[0][0]+s[1][1]+s[2][2], s[1][2]-s[2][1], s[2][0]-s[0][2], s[0][1]-s[1][0]],
            [s[1][2]-s[2][1], s[0][0]-s[1][1]-s[2][2], s[0][1]+s[1][0], s[2][0]+s[0][2]],
            [s[2][0]-s[0][2], s[0][1]+s[1][0], -s[0][0]+s[1][1]-s[2][2], s[1][2]+s[2][1]],
            [s[0][1]-s[1][0], s[2][0]+s[0][2], s[1][2]+s[2][1], -s[0][0]-s[1][1]+s[2][2]]]
        // Cyclic Jacobi rotations diagonalise the symmetric matrix.
        var vectors = (0..<4).map { i in (0..<4).map { $0 == i ? 1.0 : 0.0 } }
        for _ in 0..<64 {
            var off = 0.0
            for p in 0..<3 { for q in (p+1)..<4 { off += n[p][q]*n[p][q] } }
            if off < 1e-24 { break }
            for p in 0..<3 {
                for q in (p+1)..<4 where abs(n[p][q]) > 1e-300 {
                    let theta = (n[q][q]-n[p][p])/(2*n[p][q])
                    let t = (theta >= 0 ? 1.0 : -1.0)/(abs(theta)+(theta*theta+1).squareRoot())
                    let c = 1/(t*t+1).squareRoot(), sn = t*c
                    for k in 0..<4 {
                        let x = n[k][p], y = n[k][q]
                        n[k][p] = c*x-sn*y; n[k][q] = sn*x+c*y
                    }
                    for k in 0..<4 {
                        let x = n[p][k], y = n[q][k]
                        n[p][k] = c*x-sn*y; n[q][k] = sn*x+c*y
                    }
                    for k in 0..<4 {
                        let x = vectors[k][p], y = vectors[k][q]
                        vectors[k][p] = c*x-sn*y; vectors[k][q] = sn*x+c*y
                    }
                }
            }
        }
        let values = (0..<4).map { n[$0][$0] }
        let order = (0..<4).sorted { values[$0] > values[$1] }
        // Collinear points leave the rotation about their line free: two equal top eigenvalues.
        guard values[order[0]] > 1e-12, values[order[0]]-values[order[1]] > 1e-9*max(1,abs(values[order[0]])) else {
            throw StudioError("The alignment points are too close to one line. Pick points that span the room.")
        }
        let top = order[0]
        let q = simd_quatd(ix:vectors[1][top],iy:vectors[2][top],iz:vectors[3][top],r:vectors[0][top]).normalized
        let rotation = simd_double3x3(q)
        let offset = b-rotation*a
        var squared = 0.0
        for i in pairs.indices { squared += simd_length_squared(rotation*from[i]+offset-to[i]) }
        func column(_ v: SIMD3<Double>, _ w: Float) -> SIMD4<Float> { SIMD4(Float(v.x),Float(v.y),Float(v.z),w) }
        let transform = simd_float4x4(columns:(column(rotation.columns.0,0),column(rotation.columns.1,0),
                                               column(rotation.columns.2,0),column(offset,1)))
        return (transform,Float((squared/count).squareRoot()))
    }

    public static func read(_ url: URL) throws -> (transform: simd_float4x4, rmsMeters: Float) {
        guard let file = try? JSONDecoder().decode(File.self,from:Data(contentsOf:url)) else {
            throw StudioError("The alignment file needs {\"pairs\": [{\"capture\": [x,y,z], \"room\": [x,y,z]}, …]}.")
        }
        return try fit(file.pairs)
    }
}
