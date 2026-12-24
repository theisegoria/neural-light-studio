import Foundation
import simd

enum StateCommand {
    static func run(_ args: [String]) throws -> String {
        guard args.count >= 2 else { throw StudioError(Engine.help) }
        let source = URL(fileURLWithPath:args[1])
        let data = try Data(contentsOf:source)
        switch args[0] {
        case "state-nodes" where args.count == 2:
            return try Project.read(data).meshNodes().map { node in
                let p = node.lower, q = node.upper
                return "\(node.id)\t\(node.name)\t\(p.x),\(p.y),\(p.z) to \(q.x),\(q.y),\(q.z) m"
            }.joined(separator:"\n")
        case "states" where args.count == 6 && args[2] == "--groups" && args[4] == "--out":
            let recipe = URL(fileURLWithPath:args[3])
            let output = URL(fileURLWithPath:args[5])
            guard output.pathExtension == Studio.projectExtension, let size = try recipe.resourceValues(forKeys:[.fileSizeKey]).fileSize, size <= 1<<20 else {
                throw StudioError("Choose a group list under 1 MiB and a new lighting project.")
            }
            let groups = try JSONDecoder().decode([LightStateGroup].self,from:Data(contentsOf:recipe))
            var history = try HistoryTimeline(data:data,tool:Studio.cli)
            var p = try Project.read(history.current)
            p.stateGroups = groups.isEmpty ? nil : groups
            try history.record(p.encoded(),op:"Edit geometry states",params:["groups":String(groups.count)])
            try history.encoded().write(to:output,options:.withoutOverwriting)
            return output.path
        case "state-bake" where args.count >= 4 && args[2] == "--out":
            guard !args[3].isEmpty, !args[3].hasPrefix("--") else {
                throw StudioError("Choose a new lighting states folder after --out.")
            }
            let options = Set(args.dropFirst(4))
            let refine = options.contains("--refine-endpoints"), balance = options.contains("--balance-endpoints")
            let condition = options.contains("--condition-decoder")
            let requireEndpoints = options.contains("--require-endpoints")
            let fitOptions = options.subtracting(["--corrections","--joint-corrections","--require-endpoints"])
            let correctionOptions: Set<String> = ["--corrections","--joint-corrections"]
            let joint = options.contains("--joint-corrections")
            guard options.count == args.count-4, options.intersection(correctionOptions).count <= 1,
                  fitOptions.count <= 1,
                  fitOptions.isSubset(of:["--refine-endpoints","--balance-endpoints","--condition-decoder"]) else {
                throw StudioError(Engine.help)
            }
            let bake = try GeometryBake(Project.read(data),corrections:options.contains("--corrections"),
                                        refineEndpoints:refine,balanceEndpoints:balance,conditionDecoder:condition,
                                        jointCorrections:joint)
            if requireEndpoints, !bake.passesEndpointChecks {
                throw StudioError((["No files written."] + bake.report.endpointIssues).joined(separator: "\n"))
            }
            try bake.export(to:URL(fileURLWithPath:args[3]))
            var output = "\(bake.endpointNames.count) variants · \(bake.overlapCount) overlap samples · \(bake.baseBytes) → \(bake.bytes.count) bytes"
            if let extra = bake.correctionBytes, let version = bake.correctionVersion {
                output += " + \(extra.count) B corrections (NLRC v\(version))"
            }
            if let count = bake.jointFitPoses { output += "\nJoint fit · \(count) training poses" }
            if condition {
                output += "\nDecoder pose · " + (bake.decoderPose ?? "Base (no qualifying change)")
                if let fitted = bake.baseFittedMSE, let dedicated = bake.baseDedicatedMSE {
                    output += String(format:" · base relative MSE %.6g · dedicated %.6g",fitted,dedicated)
                } else {
                    output += " · base relative MSE unavailable at these gains"
                }
                if bake.baseMeetsTarget == false { output += "\nBase exceeds the proposed endpoint error target." }
            }
            if bake.correctionBytes != nil {
                func metric(_ value: Double?) -> String { value.map { String(format:"%.6g",$0) } ?? "—" }
                for result in bake.measuredOverlaps {
                    output += "\n\(result.name) · held-out relative MSE \(metric(result.orderedMSE)) → \(metric(result.correctedMSE)) · \(result.worsened)/\(result.receivers) worse"
                }
            } else if joint || options.contains("--corrections") {
                output += "\nNo correction rows fitted. See Report.json for available samples."
            }
            for result in bake.endpointComparisons {
                output += "\n\(result.name) · pass \(result.selectedPass) · \(result.receivers) held-out receivers · box relative MSE "
                output += String(format:"%.6g → %.6g · dedicated %.6g",result.initial,result.final,result.dedicated)
                if let pass = result.balancePass, let previous = result.beforeBalance {
                    output += String(format:" · before balance %.6g · balance pass %d",previous,pass)
                }
            }
            if balance && !bake.report.endpoints.contains(where:{ $0.balance != nil }) {
                output += "\nNo improved multi-layer endpoints qualified for balancing within the training budget."
            }
            for (index, passed) in bake.endpointChecks.enumerated() where passed == false {
                output += "\n\(bake.endpointNames[index]) exceeds the proposed endpoint error target."
            }
            if !condition && bake.endpointChecks.contains(false) {
                output += "\nTry --condition-decoder and compare the new report before shipping."
            }
            return output
        case "state-compare" where (args.count == 6 || args.count == 7 && args.last == "--metal") && args[4] == "--out":
            let output = URL(fileURLWithPath: args[5])
            let parts = args[3].split(separator: ",", omittingEmptySubsequences: false)
            let weights = parts.compactMap { Float($0) }
            guard output.pathExtension.lowercased() == "json", parts.count == weights.count,
                  (1...64).contains(weights.count) else { throw StudioError(Engine.help) }
            var inspection = try PoseInspection(project: Project.read(data), folder: URL(fileURLWithPath: args[2]), weights: weights)
            if args.count == 7 { try inspection.verifyMetal() }
            try inspection.export(to: output)
            if inspection.report.passesMetalCheck == false {
                throw StudioError("C99 and Metal differed by 0.0001 RGB or more. The pose report contains the measurements.")
            }
            return inspection.summary
        case "state-decode" where args.count == 9 || (args.count == 10 && args.last == "--latent") || (args.count == 11 && args[9] == "--corrections"):
            let state = try StateField(data)
            let components = args[2].split(separator:",",omittingEmptySubsequences:false)
            let weights = components.compactMap { Float($0) }
            let nums = args[3..<9].compactMap(Float.init)
            guard weights.count == components.count, nums.count == 6, nums.allSatisfy(\.isFinite) else { throw StudioError(Engine.help) }
            let n = V3(nums[3],nums[4],nums[5]), p = V3(nums[0],nums[1],nums[2])
            guard abs(simd_length(n)-1)<0.001 else { throw StudioError("Expected a unit normal.") }
            let values = try state.checked(weights)
            var corrections:Data?
            if args.count == 11 {
                let companion = URL(fileURLWithPath:args[10])
                guard let size = try companion.resourceValues(forKeys:[.fileSizeKey]).fileSize,size <= 65536 else {
                    throw StudioError("Expected a correction file under 64 KiB.")
                }
                let bytes = try Data(contentsOf:companion)
                try state.validateCorrections(bytes)
                corrections = bytes
            }
            let latent = args.count == 10
            let frame = try latent ? StateField(data,latent:values) : state
            let rgb = frame.decode(p,n,Array(repeating:1,count:state.layers),latent ? values.map { $0>0 ? 1:0 } : values,corrections:corrections)
            return "\(rgb.x) \(rgb.y) \(rgb.z)"
        default: throw StudioError(Engine.help)
        }
    }
}
