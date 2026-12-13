import Foundation
import LightRuntime
import simd

/// A bounded optional field, trained only from stationary training receivers.
struct StateCorrections: Sendable {
    struct Row: Codable, Sendable {
        let first, second, bins, trainingReceivers, bytes: Int
    }
    struct Check: Codable, Sendable {
        let first, second, receivers: Int
        let firstWeight, secondWeight: Float
        let ordered, corrected: ReferenceError
        let worsenedReceivers: Int
        let largestIncreaseRGB: Double
    }
    struct Study: Codable, Sendable {
        let bytes, budget, candidateCount, heldOut: Int
        let rows: [Row]
        let checks: [Check]
    }
    let bytes: Data
    let study: Study

    struct Bin {
        var count = 0
        var sum: [Float]
    }

    static func fit(_ state:StateField, geometry:StateGeometry, rows:[LightRow], rays:Int,
                    train:[Int],held:[Int],gains:[Float],study:Bool) throws -> Self {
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
        var pairs = [(Int,Int)]()
        for i in activeRows {
            for j in activeRows where i < j && rows[i].group != rows[j].group && rows[i].mask & rows[j].mask != 0 {
                let a = rows[i].patch, b = rows[j].patch
                if (40..<(40+side*side*side/8)).contains(where:{ a[$0] & b[$0] != 0 }) {
                    pairs.append((i,j))
                }
            }
        }
        // Never enumerate full scene configurations or train a separate model.
        let candidates = Array(pairs.prefix(4)) + activeRows.prefix(4).map { ($0,$0) }
        var payload = Data(), records = [Row]()
        let stride = 1+3*layerCount
        for (i,j) in candidates {
            try Task.checkCancellation()
            let budget = maximum-32-payload.count-16
            guard budget >= stride else { break }
            let training = train.filter { active(i,$0) && active(j,$0) }
            guard !training.isEmpty else { continue }
            var weights = [Float](repeating:0,count:state.count)
            weights[i] = 1
            weights[j] = i == j ? 0.5 : 1
            let raw = try trace(weights,training)
            var bins = Array(repeating:Bin(sum:[Float](repeating:0,count:stride-1)),count:96)
            var predicted = [Float](repeating:0,count:stride-1)
            for (k,id) in training.enumerated() {
                if k.isMultiple(of:256) { try Task.checkCancellation() }
                let key = state.components(position(id),faces[id].normal,weights,into:&predicted)
                bins[key].count += 1
                for channel in predicted.indices where rows[i].mask & rows[j].mask & (1 << (channel/3)) != 0 {
                    bins[key].sum[channel] += raw[k*(stride+5)+6+channel]-predicted[channel]
                }
            }
            var entries = [(key:Int, score:Float, values:[Float])]()
            for (key,bin) in bins.enumerated() where bin.count >= 4 {
                let values = bin.sum.map { $0/Float(bin.count+2) }
                let score = values.reduce(Float.zero) { $0+$1*$1 }*Float(bin.count)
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
            let info = [UInt32(i),UInt32(j),UInt32(count),scale.bitPattern]
            info.withUnsafeBytes { payload.append(contentsOf:$0) }
            payload.append(binsData)
            records.append(Row(first:i,second:j,bins:count,trainingReceivers:training.count,bytes:binsData.count+16))
        }
        var companion = Data()
        if !records.isEmpty {
            let header:[UInt32] = [0x43524c4e,1,field.withUnsafeBytes { nl_fingerprint($0.baseAddress,$0.count) },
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
                let receivers = held.filter { active(i,$0) && active(j,$0) }
                guard !receivers.isEmpty else { continue }
                let fractions:[Float] = [0.25,0.5,0.75,1]
                for a in fractions {
                    for b in i == j ? [a] : fractions {
                        try Task.checkCancellation()
                        var selection = [Float](repeating:0,count:state.count)
                        selection[i] = a
                        selection[j] = b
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
                            ordered:ReferenceError(original,reference:actual),corrected:ReferenceError(corrected,reference:actual),
                            worsenedReceivers:worse,largestIncreaseRGB:largest))
                    }
                }
            }
        }
        return Self(bytes:companion,study:Study(bytes:companion.count,budget:maximum,candidateCount:pairs.count+activeRows.count,
                                              heldOut:held.count,rows:records,checks:comparisons))
    }
}

extension StateField {
    func validateCorrections(_ data:Data) throws {
        let valid = file.withUnsafeBytes { base in data.withUnsafeBytes { correction in
            nl_validate_corrections(base.baseAddress,base.count,correction.baseAddress,correction.count)
        }}
        guard valid == 1 else { throw StudioError("Invalid state corrections or a different lighting model.") }
    }

    func components(_ p:V3,_ normal:V3,_ weights:[Float],into output:inout [Float]) -> Int {
        precondition(output.count == layers*3 && weights.count == count)
        return file.withUnsafeBytes { src in prepared.withUnsafeBytes { fields in
            withUnsafeBytes(of:p) { pos in withUnsafeBytes(of:normal) { norm in
                let x = pos.bindMemory(to:Float.self).baseAddress, n = norm.bindMemory(to:Float.self).baseAddress
                nl_state_components(src.baseAddress,fields.baseAddress,weights,x,n,nil,nil,nil,&output)
                return Int(nl_correction_key(src.baseAddress,x,n))
            }}
        }}
    }
}
