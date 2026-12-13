import Foundation

extension StudioBench {
    static func measure(_ gate: String) throws -> ([BenchMetric],Int) {
        guard ["cpu","gpu"].contains(gate) else {
            throw StudioError("Available benchmark gates for this build: cpu, gpu.")
        }
        func elapsed(_ start: UInt64) -> Double { Double(DispatchTime.now().uptimeNanoseconds-start)/1e6 }
        var rows = [BenchMetric]()

        let p = Project()
        if gate == "cpu" {
            let reference = try CPUReport.run(p,compareMetal:false)
            rows.append(BenchMetric("light.cornell.cpuTrace",reference.cpuMilliseconds,"ms"))
            rows.append(BenchMetric("light.cornell.unlit",Double(reference.heldOutCount-reference.litCount),"samples"))
        } else {
            let field = try Bake(p)
            let errors = field.compare(Engine.gains(p))
            for (i,name) in ["neural","sh2","visibility"].enumerated() {
                rows.append(BenchMetric("light.cornell.relmse."+name,errors[0][i+1],"relative MSE"))
                rows.append(BenchMetric("light.cornell.boundary."+name,errors[1][i+1],"relative MSE"))
            }
            rows.append(BenchMetric("light.cornell.field",Double(field.field.bytes.count),"bytes"))
            let shader = try String(contentsOf:Engine.decoderDirectory().appendingPathComponent("nlight_decode.metal"),encoding:.utf8)
            let profile = try DecodeProfile.measure(field,gains:Engine.gains(p),shader:shader)
            rows.append(BenchMetric("light.decode.1440p",profile.medianGPUTimeMS,"ms"))
            rows.append(BenchMetric("light.decode.cpuDistance",Double(profile.maxReferenceDistance),"RGB",threshold:0.0001))
        }
        return (rows,1729)
    }
}
