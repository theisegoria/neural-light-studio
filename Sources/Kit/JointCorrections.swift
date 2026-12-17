import Foundation

extension StateCorrections.Candidate {
    var members: [Int] {
        if i == j { return [i] }
        return third.map { [i, j, $0] } ?? [i, j]
    }

    /// Every sampled receiver is inside all selected row patches. Match the
    /// layer-specific replacement fades in nl_correct_layers, before rounding.
    func influence(weights: [Float], rows: [LightRow], layer: Int, selected: [Int]) -> Double {
        let bit = UInt32(1) << layer
        guard weights[i] > 0, weights[j] > 0, rows[i].mask & rows[j].mask & bit != 0 else { return 0 }
        if let third {
            return rows[third].mask & bit == 0 ? 0 : Double(weights[i] * weights[j] * weights[third])
        }
        var value = i == j ? 4 * weights[i] * (1 - weights[i]) : weights[i] * weights[j]
        for other in selected where rows[other].mask & bit != 0 {
            if i == j ? other > i : (other != i && other != j) { value *= 1 - weights[other] }
        }
        return Double(value)
    }

    var poses: [[Float]] {
        if i == j { return [[0.25], [0.5], [0.75]] }
        let steps: [Float] = [0.35, 0.70, 1]
        var result = [[Float]]()
        for a in steps {
            for b in steps {
                if third == nil { result.append([a, b]) }
                else { for c in steps { result.append([a, b, c]) } }
            }
        }
        return result
    }
}

extension StateCorrections {
    /// One regularized least-squares problem per spatial bin and light layer.
    /// There are at most ten unknowns and three right-hand sides (R, G, B).
    struct JointSystem {
        private let count, width: Int
        private var matrix: [Double]

        init(count: Int) {
            self.count = count
            width = count + 3
            matrix = [Double](repeating: 0, count: count * width)
        }

        mutating func add(_ basis: [Double], residual: SIMD3<Double>, weight: Double) {
            for i in 0..<count where basis[i] != 0 {
                let row = i * width, x = weight * basis[i]
                for j in 0..<count where basis[j] != 0 { matrix[row + j] += x * basis[j] }
                for c in 0..<3 { matrix[row + count + c] += x * residual[c] }
            }
        }

        mutating func solve() {
            // The +2 prior follows the independent estimator. It makes the
            // normal matrix positive definite even for unseen or identical rows.
            for i in 0..<count {
                let row = i * width
                let pivot = matrix[row + i] + 2
                for k in (i + 1)..<width { matrix[row + k] /= pivot }
                for j in 0..<count where j != i {
                    let other = j * width, scale = matrix[other + i]
                    if scale == 0 { continue }
                    for k in (i + 1)..<width { matrix[other + k] -= scale * matrix[row + k] }
                }
            }
        }

        func coefficient(_ row: Int, channel: Int) -> Float {
            Float(matrix[row * width + count + channel])
        }
    }

    struct JointFit {
        let version: UInt32
        let counts: [[Int]]
        let systems: [JointSystem]
        let poses: Int

        func coefficients(row: Int, key: Int, layers: Int) -> [Float] {
            (0..<(layers * 3)).map { systems[key * layers + $0 / 3].coefficient(row, channel: $0 % 3) }
        }
    }

    /// No held-out positions, measurements, or gains enter this fit. Count
    /// support once per physical receiver, irrespective of how many poses use it.
    static func fitJoint(_ field: StateField, geometry: StateGeometry, rows: [LightRow], rays: Int,
                         candidates: [Candidate], training: [[Int]], version: UInt32) throws -> JointFit {
        let layers = field.layers, bins = version == 2 ? 192 : 96
        let side = Int(field.file[8]), faces = geometry.queries, room = geometry.source
        var systems = [JointSystem](repeating: JointSystem(count: candidates.count), count: bins * layers)
        var counts = [[Int]](repeating: [Int](repeating: 0, count: bins), count: candidates.count)
        var prediction = [Float](repeating: 0, count: layers * 3)
        var poses = 0
        for (row, candidate) in candidates.enumerated() {
            try Task.checkCancellation()
            let indices = training[row]
            guard !indices.isEmpty, version == 2 || candidate.third == nil else { continue }
            let members = candidate.members
            for (step, pose) in candidate.poses.enumerated() {
                try Task.checkCancellation()
                var weights = [Float](repeating: 0, count: field.count)
                for (index, value) in zip(members, pose) { weights[index] = value }
                let basis = (0..<layers).map { layer in
                    candidates.map { $0.influence(weights: weights, rows: rows, layer: layer, selected: members) }
                }
                let scene = try geometry.scene(weights)
                let measured = try CPUReference.sample(scene, faces, rays: rays, layers: layers, indices: indices)
                let walls = try ProbeStudy.wallSamples(scene, faces, indices: indices, side: side)
                var wall = 0
                for (sample, id) in indices.enumerated() {
                    if sample.isMultiple(of: 256) { try Task.checkCancellation() }
                    let p = room.origin + faces[id].center * room.extent
                    let key = field.components(p, faces[id].normal, weights, version: version, into: &prediction)
                    if step == 0 { counts[row][key] += 1 }
                    // wallSamples preserves the order of the input receivers.
                    var weight = 1.0
                    if wall < walls.count && walls[wall].index == id {
                        weight += 0.5 * Double(walls[wall].blockedWeight)
                        wall += 1
                    }
                    for layer in 0..<layers {
                        var delta = SIMD3<Double>.zero
                        for c in 0..<3 {
                            let j = layer * 3 + c
                            delta[c] = Double(measured[sample * (6 + layers * 3) + 6 + j] - prediction[j])
                        }
                        systems[key * layers + layer].add(basis[layer], residual: delta, weight: weight)
                    }
                }
                poses += 1
            }
        }
        for i in systems.indices { systems[i].solve() }
        return JointFit(version: version, counts: counts, systems: systems, poses: poses)
    }
}
