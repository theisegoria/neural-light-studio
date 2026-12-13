import Foundation

/// Merges scanned mesh anchors into one room, grouped by surface class, and
/// decimates it by vertex clustering until it fits the studio importer.
public enum RoomScan {
    /// ARKit's mesh classes, by raw value.
    public static let classNames = ["none", "wall", "floor", "ceiling", "table", "seat", "window", "door"]
    public static let defaultBaseColor = SIMD3<Float>(repeating: 0.5)

    public struct Result: Sendable, Equatable {
        public var surfaces: [RoomSurface]
        /// The cluster size that was needed, in metres.
        public var cellSize: Float
        public var sourceTriangles: Int
        public var triangles: Int { surfaces.reduce(0) { $0 + $1.triangleCount } }
    }

    private struct Cell: Hashable { let x, y, z: Int32 }
    private struct Face: Hashable { let a, b, c: Int32 }

    /// Vertices closer than `cellSize` are merged to their mean. Triangles that
    /// collapse or repeat are dropped. If more than `maximumTriangles` remain, the
    /// cell grows by half and the merge runs again.
    public static func merge(_ anchors: [ScanAnchor], cellSize: Float = 0.04, maximumTriangles: Int = 200_000,
                             colors: [String: SIMD3<Float>] = [:]) throws -> Result {
        guard cellSize.isFinite, cellSize > 0, (1...RoomGLTF.maximumTriangles).contains(maximumTriangles) else {
            throw CaptureError("Choose a positive cell size and a triangle limit the studio imports.")
        }
        var world = [SIMD3<Float>](), triangles = [(a: Int, b: Int, c: Int, name: String)]()
        for anchor in anchors {
            guard anchor.transform.count == 16, anchor.transform.allSatisfy(\.isFinite), anchor.indices.count % 3 == 0,
                  anchor.classes.count == anchor.indices.count / 3,
                  anchor.indices.allSatisfy({ Int($0) < anchor.positions.count }) else {
                throw CaptureError("A scanned mesh anchor has invalid indices, classes or transform.")
            }
            let m = anchor.transform, base = world.count
            for p in anchor.positions {
                let q = SIMD3(m[0] * p.x + m[4] * p.y + m[8] * p.z + m[12],
                              m[1] * p.x + m[5] * p.y + m[9] * p.z + m[13],
                              m[2] * p.x + m[6] * p.y + m[10] * p.z + m[14])
                guard q.x.isFinite, q.y.isFinite, q.z.isFinite, abs(q.x) < 1e5, abs(q.y) < 1e5, abs(q.z) < 1e5 else {
                    throw CaptureError("A scanned vertex is not a usable position.")
                }
                world.append(q)
            }
            for t in 0..<(anchor.indices.count / 3) {
                triangles.append((base + Int(anchor.indices[3 * t]), base + Int(anchor.indices[3 * t + 1]),
                                  base + Int(anchor.indices[3 * t + 2]), anchor.classes[t].isEmpty ? "none" : anchor.classes[t]))
            }
        }
        guard !triangles.isEmpty else { throw CaptureError("The scan has no triangles yet.") }
        var size = cellSize
        for _ in 0..<40 {
            var ids = [Cell: Int32](), sums = [SIMD3<Float>](), counts = [Float]()
            var cluster = [Int32](repeating: 0, count: world.count)
            for (i, p) in world.enumerated() {
                let cell = Cell(x: Int32((p.x / size).rounded(.down)), y: Int32((p.y / size).rounded(.down)),
                                z: Int32((p.z / size).rounded(.down)))
                if let id = ids[cell] { cluster[i] = id; sums[Int(id)] += p; counts[Int(id)] += 1 }
                else {
                    let id = Int32(sums.count)
                    ids[cell] = id; cluster[i] = id; sums.append(p); counts.append(1)
                }
            }
            var order = [String](), faces = [String: [Face]](), seen = Set<Face>(), total = 0
            for t in triangles {
                let a = cluster[t.a], b = cluster[t.b], c = cluster[t.c]
                guard a != b, b != c, a != c else { continue }
                let low = min(a, b, c), high = max(a, b, c)
                guard seen.insert(Face(a: low, b: a ^ b ^ c ^ low ^ high, c: high)).inserted else { continue }
                if faces[t.name] == nil { order.append(t.name); faces[t.name] = [] }
                faces[t.name]?.append(Face(a: a, b: b, c: c))
                total += 1
            }
            if total > maximumTriangles { size *= 1.5; continue }
            guard total > 0 else { throw CaptureError("Every scanned triangle collapsed. Use a smaller cell size.") }
            let surfaces = order.sorted().map { name -> RoomSurface in
                var local = [Int32: UInt32](), positions = [SIMD3<Float>](), indices = [UInt32]()
                for face in faces[name] ?? [] {
                    for id in [face.a, face.b, face.c] {
                        if let index = local[id] { indices.append(index) }
                        else {
                            let index = UInt32(positions.count)
                            local[id] = index
                            positions.append(sums[Int(id)] / counts[Int(id)])
                            indices.append(index)
                        }
                    }
                }
                return RoomSurface(name: name, baseColor: colors[name] ?? defaultBaseColor, positions: positions, indices: indices)
            }
            return Result(surfaces: surfaces, cellSize: size, sourceTriangles: triangles.count)
        }
        throw CaptureError("The scan could not be reduced to \(maximumTriangles) triangles.")
    }

    /// The base colour of a surface from a sample of it and a gray card in the same
    /// light: sample ÷ card × the card's reflectance, limited to 0…1.
    public static func baseColor(sample: SIMD3<Float>, card: SIMD3<Float>, reflectance: Float = 0.18) -> SIMD3<Float>? {
        guard card.min() > 0, sample.min() >= 0, reflectance > 0 else { return nil }
        return (sample / card * reflectance).clamped(lowerBound: .zero, upperBound: .one)
    }
}
