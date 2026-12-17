import Foundation
import LightRuntime
import simd

/// A bounded optional field, trained only from stationary training receivers.
struct StateCorrections: Sendable {
    struct Row: Codable, Sendable {
        let first, second, bins, trainingReceivers, bytes: Int
        let third: Int?
    }
    struct Check: Codable, Sendable {
        let first, second, receivers: Int
        let firstWeight, secondWeight: Float
        let third: Int?
        let thirdWeight: Float?
        let ordered, corrected: ReferenceError
        let worsenedReceivers: Int
        let largestIncreaseRGB: Double
    }
    struct Study: Codable, Sendable {
        let bytes, budget, candidateCount, heldOut: Int
        let version: Int?
        /// Absent on earlier reports and on the independent fit.
        let jointFitPoses: Int?
        let rows: [Row]
        let checks: [Check]
    }
    let bytes: Data
    let study: Study

    struct Bin {
        var count = 0
        var sum: [Float]
    }

    struct Candidate {
        let i, j: Int
        let third: Int?
    }

    static func fit(_ state:StateField, geometry:StateGeometry, rows:[LightRow], rays:Int,
                    train:[Int],held:[Int],gains:[Float],study:Bool,joint:Bool = false) throws -> Self {
        let field = state.file, side = Int(field[8]), layerCount = state.layers
        let maximum = min(65536,Int(field.withUnsafeBytes { $0.loadUnaligned(fromByteOffset:40,as:UInt32.self) })/4)
        let faces = geometry.queries, room = geometry.source
        func position(_ index:Int) -> V3 { room.origin+faces[index].center*room.extent }
        func active(_ row:Int,_ index:Int) -> Bool {
            let q = (position(index)-room.origin)/room.extent
            guard simd_reduce_min(q) >= 0 && simd_reduce_max(q) <= 1 else { return false }
            func axis(_ x:Float) -> Int { min(side-1,Int(x*Float(side))) }
            let id = axis(q.x)+side*(axis(q.y)+side*axis(q.z))
            return rows[row].patch[40+id/8] & (1 << (id%8)) != 0
        }
        func trace(_ weights:[Float],_ indices:[Int]) throws -> [Float] {
            try CPUReference.sample(geometry.scene(weights),faces,rays:rays,layers:layerCount,indices:indices)
        }
        let activeRows = rows.indices.filter { !rows[$0].patch.isEmpty }
        var pairs = [Candidate](), triples = [Candidate](), eligible = activeRows.count
        let bitmap = 40..<(40+side*side*side/8)
        for i in activeRows {
            try Task.checkCancellation()
            for j in activeRows where i < j && rows[i].group != rows[j].group && rows[i].mask & rows[j].mask != 0 {
                let a = rows[i].patch, b = rows[j].patch
                guard bitmap.contains(where:{ a[$0] & b[$0] != 0 }) else { continue }
                eligible += 1
                if pairs.count < 4 { pairs.append(Candidate(i:i,j:j,third:nil)) }
                // Only inspect metadata for unselected combinations. Do not allocate a
                // scene or accumulate training buffers per tuple.
                for k in activeRows where k > j && rows[k].group != rows[j].group && rows[k].group != rows[i].group {
                    guard rows[i].mask & rows[j].mask & rows[k].mask != 0 else { continue }
                    let c = rows[k].patch
                    guard bitmap.contains(where:{ a[$0] & b[$0] & c[$0] != 0 }) else { continue }
                    eligible += 1
                    if triples.count < 2 { triples.append(Candidate(i:i,j:j,third:k)) }
                }
            }
        }
        // Try triples first so a failed fit still writes the original v1 layout.
        let candidates = triples + pairs + activeRows.prefix(4).map { Candidate(i:$0,j:$0,third:nil) }
        func receivers(_ candidate: Candidate) throws -> [Int] {
            let members = candidate.members
            return try train.filter { id in
                if id.isMultiple(of: 256) { try Task.checkCancellation() }
                return members.allSatisfy { active($0,id) }
            }
        }
        let samples = try joint ? candidates.map(receivers) : []
        var fitted: JointFit?
        var jointFitPoses = 0
        var payload = Data(), records = [Row]()
        let stride = 1+3*layerCount
        for (index,candidate) in candidates.enumerated() {
            try Task.checkCancellation()
            let i = candidate.i, j = candidate.j, third = candidate.third
            let v2 = third != nil || records.first?.third != nil
            let rowSize = v2 ? 20 : 16
            // Share space across v2 candidates, returning any unused space to
            // later rows. Include padding before selecting bins.
            let allowance = (maximum-32-payload.count)/(v2 ? candidates.count-index : 1)
            let budget = (allowance-rowSize) & ~3
            guard budget >= stride else { continue }
            let training = try joint ? samples[index] : receivers(candidate)
            guard !training.isEmpty else { continue }
            let format: UInt32 = v2 ? 2 : 1
            var bins = [Bin]()
            if joint {
                // If neither triple survives the byte and support limits, refit
                // for v1's coarser bins and two-active-state decoder.
                if fitted?.version != format {
                    let fit = try fitJoint(state,geometry:geometry,rows:rows,rays:rays,
                                           candidates:candidates,training:samples,version:format)
                    jointFitPoses += fit.poses
                    fitted = fit
                }
            } else {
                var weights = [Float](repeating:0,count:state.count)
                weights[i] = 1
                weights[j] = i == j ? 0.5 : 1
                var mask = rows[i].mask & rows[j].mask
                if let third {
                    weights[third] = 1
                    mask &= rows[third].mask
                }
                let raw = try trace(weights,training)
                bins = Array(repeating:Bin(sum:[Float](repeating:0,count:stride-1)),count:v2 ? 192:96)
                var predicted = [Float](repeating:0,count:stride-1)
                for (k,id) in training.enumerated() {
                    if k.isMultiple(of:256) { try Task.checkCancellation() }
                    let key = state.components(position(id),faces[id].normal,weights,version:format,into:&predicted)
                    bins[key].count += 1
                    for channel in predicted.indices where mask & (1 << (channel/3)) != 0 {
                        bins[key].sum[channel] += raw[k*(stride+5)+6+channel]-predicted[channel]
                    }
                }
            }
            var entries = [(key:Int, score:Float, values:[Float])]()
            let counts = fitted?.counts[index] ?? bins.map(\.count)
            for (key,count) in counts.enumerated() where count >= 4 {
                let values = fitted?.coefficients(row:index,key:key,layers:layerCount)
                    ?? bins[key].sum.map { $0/Float(count+2) }
                let score = values.reduce(Float.zero) { $0+$1*$1 }*Float(count)
                if score > 1e-16 && score.isFinite { entries.append((key,score,values)) }
            }
            let selected = entries.sorted { $0.score != $1.score ? $0.score > $1.score : $0.key < $1.key }
                .prefix(budget/stride).sorted { $0.key < $1.key }
            guard let peak = selected.flatMap(\.values).map(abs).max(),peak > 0 else { continue }
            let scale = peak/127
            var binsData = Data()
            for entry in selected {
                let q = entry.values.map { Int8(clamping:Int(($0/scale).rounded())) }
                if q.allSatisfy({ $0 == 0 }) { continue }
                binsData.append(UInt8(entry.key))
                binsData.append(contentsOf:q.map { UInt8(bitPattern:$0) })
            }
            let count = binsData.count/stride
            guard count > 0 else { continue }
            while binsData.count%4 != 0 { binsData.append(0) }
            var info = [UInt32(i),UInt32(j)]
            if v2 { info.append(UInt32(third ?? j)) }
            info.append(contentsOf:[UInt32(count),scale.bitPattern])
            info.withUnsafeBytes { payload.append(contentsOf:$0) }
            payload.append(binsData)
            records.append(Row(first:i,second:j,bins:count,trainingReceivers:training.count,bytes:binsData.count+rowSize,third:third))
        }
        var companion = Data()
        let version = records.first?.third == nil ? 1 : 2
        if !records.isEmpty {
            let header:[UInt32] = [0x43524c4e,UInt32(version),field.withUnsafeBytes { nl_fingerprint($0.baseAddress,$0.count) },
                UInt32(records.count),UInt32(layerCount),UInt32(payload.count+32),
                payload.withUnsafeBytes { nl_fingerprint($0.baseAddress,$0.count) },0]
            header.withUnsafeBytes { companion.append(contentsOf:$0) }
            companion.append(payload)
            try state.validateCorrections(companion)
        }
        // The bytes are final before any held-out geometry is evaluated.
        var comparisons = [Check]()
        if study {
            for row in records {
                let i = row.first, j = row.second
                let receivers = held.filter { id in
                    active(i,id) && active(j,id) && (row.third.map { active($0,id) } ?? true)
                }
                guard !receivers.isEmpty else { continue }
                let fractions:[Float] = [0.25,0.5,0.75,1]
                for a in fractions {
                    for b in i == j ? [a] : fractions {
                        for c in row.third == nil ? [0] : fractions {
                            try Task.checkCancellation()
                            var selection = [Float](repeating:0,count:state.count)
                            selection[i] = a
                            selection[j] = b
                            if let k = row.third { selection[k] = c }
                            let raw = try trace(selection,receivers)
                            let actual = receivers.indices.map { CPUReference.mixed(raw,row:$0,gains:gains) }
                            func evaluate(_ bytes:Data?) -> [V3] {
                                receivers.map { state.decode(position($0),faces[$0].normal,gains,selection,corrections:bytes) }
                            }
                            let original = evaluate(nil), corrected = evaluate(companion)
                            var worse = 0, largest = 0.0
                            for k in actual.indices {
                                let increase = Double(simd_distance(corrected[k],actual[k])-simd_distance(original[k],actual[k]))
                                if increase > 0 { worse += 1; largest = max(largest,increase) }
                            }
                            comparisons.append(Check(first:i,second:j,receivers:receivers.count,firstWeight:a,secondWeight:b,
                                third:row.third,thirdWeight:row.third == nil ? nil : c,
                                ordered:ReferenceError(original,reference:actual),corrected:ReferenceError(corrected,reference:actual),
                                worsenedReceivers:worse,largestIncreaseRGB:largest))
                        }
                    }
                }
            }
        }
        return Self(bytes:companion,study:Study(bytes:companion.count,budget:maximum,candidateCount:eligible,
                        heldOut:held.count,version:records.isEmpty ? nil : version,
                        jointFitPoses:joint ? jointFitPoses : nil,rows:records,checks:comparisons))
    }
}

extension StateField {
    func validateCorrections(_ data:Data) throws {
        let valid = file.withUnsafeBytes { base in data.withUnsafeBytes { correction in
            nl_validate_corrections(base.baseAddress,base.count,correction.baseAddress,correction.count)
        }}
        guard valid == 1 else { throw StudioError("Invalid state corrections or a different lighting model.") }
    }

    func components(_ p:V3,_ normal:V3,_ weights:[Float],version:UInt32,into output:inout [Float]) -> Int {
        precondition(output.count == layers*3 && weights.count == count)
        return file.withUnsafeBytes { src in prepared.withUnsafeBytes { fields in
            withUnsafeBytes(of:p) { pos in withUnsafeBytes(of:normal) { norm in
                let x = pos.bindMemory(to:Float.self).baseAddress, n = norm.bindMemory(to:Float.self).baseAddress
                nl_state_components(src.baseAddress,fields.baseAddress,weights,x,n,nil,nil,nil,&output)
                return Int(nl_correction_key_version(src.baseAddress,x,n,version))
            }}
        }}
    }
}
