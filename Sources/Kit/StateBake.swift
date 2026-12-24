import Foundation
import simd

struct GeometryStudy: Codable, Sendable {
    struct Conditioning: Codable, Sendable {
        let trainingReceivers: Int
        let squaredChanges: [Double]
        let selectedRow: Int?
        let baseFitted, baseDedicated: ReferenceError?
        let meetsProposedLimit: Bool?
    }
    struct Endpoint: Codable, Sendable {
        let group, variant: String
        let changedCells, heldOutActive, heldOutInBox, patchBytes: Int
        let lowerCell, upperExclusive: [Int]
        let affectedLayers: [Int]
        let fitted, dedicated, baseOnly: ReferenceError?
        let boxFitted, boxDedicated: ReferenceError?
        let boxUnrefined: ReferenceError?
        let refinement: EndpointRefinement?
        let boxBeforeBalance: ReferenceError?
        let balance: EndpointBalance?
        let meetsProposedLimit: Bool?
        let skipped: String?
    }
    struct Pose: Codable, Sendable {
        let variant: Int
        let fraction: Float
        let decoded, latent, tracedBlend, baseOnly: ReferenceError
        let decodeMS, latentMS, prepareMS: Double
    }
    struct Overlap: Codable, Sendable {
        let selectedRows: [Int]
        let affected: Int
        let ordered, latent, baseOnly: ReferenceError?
    }
    let baseBytes, totalBytes, tableBytes, preparedBytes, heldOut: Int
    let lamps: [Float]
    let endpoints: [Endpoint]
    let poses: [Pose]
    let overlap: Overlap?
    let corrections: StateCorrections.Study?
    let conditioning: Conditioning?
    let poseInputs: PoseInputs?

    /// Use the measurements from this bake only. A variant with no active
    /// cells has no patch to compare, while a changed but unscored pose is
    /// unknown, not a successful comparison.
    var endpointIssues: [String] {
        var issues = [String]()
        func check(_ name: String, _ passed: Bool?) {
            switch passed {
            case true: break
            case false: issues.append("\(name) exceeds the endpoint error target.")
            case nil: issues.append("\(name) has no endpoint error measurement.")
            }
        }
        if let conditioning { check("Base", conditioning.meetsProposedLimit) }
        for row in endpoints where row.changedCells > 0 {
            check(row.group + " / " + row.variant, row.meetsProposedLimit)
        }
        return issues
    }
}

/// Rank single poses on the training split before fitting the shared decoder.
/// The score is the squared RGB change over lamps, independent of preview gains.
private struct DecoderSelection {
    var changes = [Double]()
    var slot: Int?
    var selected = [Float]()

    mutating func consider(_ values:[Float], base:[Float], layers:Int) throws {
        let width = 6+3*layers
        var score = 0.0, changed = false
        for i in 0..<(values.count/width) {
            if i.isMultiple(of:1024) { try Task.checkCancellation() }
            for k in 0..<layers {
                let a = CPUReference.layer(base,row:i,count:layers,light:k)
                let b = CPUReference.layer(values,row:i,count:layers,light:k)
                if simd_distance(a,b) > 0.02*max(0.001,simd_length(a)) { changed = true }
                score += Double(simd_length_squared(b-a))
            }
        }
        if changed && score > (slot.map { changes[$0] } ?? 0) {
            slot = changes.count
            selected = values
        }
        changes.append(score)
    }
}

public struct GeometryBake: Sendable {
    /// A full pose that can be replayed without retraining or changing a document.
    public struct MeasuredOverlap: Sendable {
        public let name: String
        public let weights: [Float]
        public let orderedMSE, correctedMSE: Double?
        public let receivers, worsened: Int
    }
    public let measuredOverlaps: [MeasuredOverlap]
    public struct EndpointComparison: Sendable, Identifiable {
        public let id: [String]
        public let name: String
        public let initial, final, dedicated: Double
        public let receivers, selectedPass: Int
        public let balancePass: Int?
        public let beforeBalance: Double?
        public let meetsTarget: Bool
    }
    public var endpointComparisons: [EndpointComparison] {
        report.endpoints.compactMap { e in
            guard let refinement = e.refinement, let initial = e.boxUnrefined?.relativeMSE,
                  let final = e.boxFitted?.relativeMSE, let dedicated = e.boxDedicated?.relativeMSE,
                  let meetsTarget = e.meetsProposedLimit else { return nil }
            return EndpointComparison(id:[e.group,e.variant],name:e.group+" / "+e.variant, initial:initial, final:final, dedicated:dedicated,
                receivers:e.heldOutInBox, selectedPass:refinement.selectedPass, balancePass:e.balance?.selectedPass,
                beforeBalance:e.boxBeforeBalance?.relativeMSE, meetsTarget:meetsTarget)
        }
    }
    public var correctionVersion: Int? { report.corrections?.version }
    public var jointFitPoses: Int? { report.corrections?.jointFitPoses }
    let geometry: StateGeometry
    let field: StateField
    let report: GeometryStudy
    let exposure: Float
    let traceRays: Int
    public var bytes: Data { field.file }
    public let correctionBytes: Data?
    /// Sidecar bytes when the project has custom layer names or explicit lights.
    public let layerNameBytes: Data?
    public var endpointNames: [String] { field.names }
    public var groups: [LightStateGroup] { geometry.groups }
    public var patchSizes: [Int] { report.endpoints.map(\.patchBytes) }
    public var endpointChecks: [Bool?] { report.endpoints.map(\.meetsProposedLimit) }
    public var overlapCount: Int { report.overlap?.affected ?? 0 }
    public var baseBytes: Int { report.baseBytes }
    public var requestedConditioning: Bool { report.conditioning != nil }
    public var decoderPose: String? { report.conditioning?.selectedRow.map { endpointNames[$0] } }
    public var baseFittedMSE: Double? { report.conditioning?.baseFitted?.relativeMSE }
    public var baseDedicatedMSE: Double? { report.conditioning?.baseDedicated?.relativeMSE }
    public var baseMeetsTarget: Bool? { report.conditioning?.meetsProposedLimit }
    public var passesEndpointChecks: Bool { report.endpointIssues.isEmpty }

    public init(_ project: Project,study: Bool = true,corrections:Bool = false,refineEndpoints:Bool = false,
                balanceEndpoints:Bool = false,conditionDecoder:Bool = false,jointCorrections:Bool = false,
                progress: @Sendable (Int,Int) -> Void = { _,_ in }) throws {
        guard !conditionDecoder || (!refineEndpoints && !balanceEndpoints) else {
            throw StudioError("Conditioning already includes refinement and balancing. Choose one endpoint fit.")
        }
        guard let power = Int(exactly:project["level"]), (2...4).contains(power),
              let layers = Int(exactly:project["layers"]), (1...32).contains(layers),
              let rays = Int(exactly:project["rays"]), (1...256).contains(rays),
              let epochs = Int(exactly:project["epochs"]), (1...50).contains(epochs) else {
            throw StudioError("Check the grid size, lamp count, ray budget and training passes.")
        }
        let geometry = try StateGeometry(project)
        layerNameBytes = project.layerNames != nil || project.lights != nil ? try LightNames(project).encoded() : nil
        let side = 1<<power, width = 6+3*layers
        let gains = Engine.gains(project), faces = geometry.queries
        let train = faces.indices.filter { $0%7 != 3 }, held = faces.indices.filter { $0%7 == 3 }
        let variants = geometry.groups.reduce(0) { $0+$1.variants.count }
        let rankingSteps = conditionDecoder ? variants : 0
        let steps = rankingSteps + variants
        let zero = [Float](repeating:0,count:variants)
        guard !train.isEmpty && !held.isEmpty else { throw StudioError("Need stationary training and validation surfaces.") }
        func sample(_ weights: [Float], _ selected: [Int]? = nil) throws -> [Float] {
            try CPUReference.sample(geometry.scene(weights),faces,rays:rays,layers:layers,indices:selected)
        }
        func rows(_ raw: [Float], _ indices: [Int]) -> [Float] {
            var values = [Float]()
            values.reserveCapacity(width*indices.count)
            for i in indices { values.append(contentsOf:raw[(i*width)..<(i*width+width)]) }
            return values
        }
        func fit(_ raw: [Float]) throws -> Field {
            try Field(scene:geometry.source,rows:rows(raw,train),side:side,layers:layers,epochs:epochs)
        }
        func world(_ i: Int) -> V3 { geometry.source.origin+faces[i].center*geometry.source.extent }
        func cell(_ i: Int) -> Int {
            let p = (world(i)-geometry.source.origin)/geometry.source.extent * Float(side)
            func axis(_ n: Float) -> Int { min(side-1,max(0,Int(n))) }
            return axis(p.x)+side*(axis(p.y)+side*axis(p.z))
        }
        func mixed(_ raw: [Float],_ i: Int) -> V3 { CPUReference.mixed(raw,row:i,gains:gains) }
        func maskValues(_ point: V3,_ normal: V3, _ field: Field) -> V3 { field.decode(point,normal,gains) }
        let raw = try sample(zero)
        var selection = DecoderSelection()
        let base: Field
        if conditionDecoder {
            progress(0,steps)
            let baseRows = rows(raw,train)
            for slot in zero.indices {
                try Task.checkCancellation()
                var weights = zero
                weights[slot] = 1
                try selection.consider(sample(weights,train),base:baseRows,layers:layers)
                progress(slot+1,steps)
            }
            try Task.checkCancellation()
            if selection.slot != nil {
                base = try Field(scene:geometry.source,rows:baseRows,side:side,layers:layers,epochs:epochs,
                                 condition:selection.selected)
                selection.selected.removeAll()
            } else {
                base = try fit(raw)
            }
        } else {
            base = try fit(raw)
        }
        let basePredicted = held.map { maskValues(world($0),faces[$0].normal,base) }
        let baseTruth = held.map { mixed(raw,$0) }
        var conditioning: GeometryStudy.Conditioning?
        if conditionDecoder {
            var fitted, dedicated: ReferenceError?
            var passed: Bool?
            if study {
                let independent = try selection.slot == nil ? base : fit(raw)
                fitted = ReferenceError(basePredicted,reference:baseTruth)
                dedicated = ReferenceError(held.map { maskValues(world($0),faces[$0].normal,independent) },reference:baseTruth)
                if let a = fitted?.relativeMSE, let b = dedicated?.relativeMSE { passed = a <= 1.1*b }
            }
            conditioning = .init(trainingReceivers:train.count,squaredChanges:selection.changes,
                                 selectedRow:selection.slot,baseFitted:fitted,baseDedicated:dedicated,
                                 meetsProposedLimit:passed)
        }
        var table = [LightRow](), endpoints = [GeometryStudy.Endpoint]()
        var endpointTruth = [[V3]](), overlap = [Int:Int]()
        var simultaneous = zero
        if !conditionDecoder { progress(0,steps) }
        for (gi,g) in geometry.groups.enumerated() {
            for (vi,v) in g.variants.enumerated() {
                try Task.checkCancellation()
                let slot = table.count
                var selection = zero
                selection[slot] = 1
                let variant = try sample(selection)
                let truth = held.map { mixed(variant,$0) }
                endpointTruth.append(truth)
                var cells = Set<Int>(), mask: UInt32 = 0
                for i in train {
                    for k in 0..<layers {
                        let a = CPUReference.layer(raw,row:i,count:layers,light:k)
                        let b = CPUReference.layer(variant,row:i,count:layers,light:k)
                        if simd_distance(a,b) > 0.02*max(0.001,simd_length(a)) {
                            cells.insert(cell(i))
                            mask |= UInt32(1) << k
                        }
                    }
                }
                var lower = [Int](repeating:side,count:3), upper = [Int](repeating:0,count:3)
                for var id in cells {
                    for k in 0..<3 {
                        lower[k] = min(lower[k],id%side)
                        upper[k] = max(upper[k],id%side+1)
                        id /= side
                    }
                }
                var patch = Data(), reason: String?
                var adjusted: ReferenceError?, dedicated: ReferenceError?, fixed: ReferenceError?
                var boxFitted: ReferenceError?, boxDedicated: ReferenceError?
                var boxUnrefined: ReferenceError?, refinement: EndpointRefinement?
                var boxBeforeBalance: ReferenceError?, balance: EndpointBalance?
                var inBox = 0
                let local = held.indices.filter { cells.contains(cell(held[$0])) }
                if cells.isEmpty {
                    reason = "No stationary training receiver crossed the 2% threshold."
                } else {
                    let training = rows(variant,train.filter { cells.contains(cell($0)) })
                    let ordinary = try DoorPatch.fit(base:base,cells:cells,rows:training,epochs:epochs*3)
                    let refined: DoorPatch
                    if (refineEndpoints || balanceEndpoints || conditionDecoder) && ordinary.prepared.bytes != base.bytes {
                        (refined,refinement) = try ordinary.refined(cells:cells,rows:training,mask:mask,epochs:epochs)
                    } else {
                        refined = ordinary
                    }
                    let fitted: DoorPatch
                    if balanceEndpoints || conditionDecoder, let refinement, refinement.selectedPass > 0 {
                        (fitted,balance) = try refined.balanced(cells:cells,rows:training,mask:mask)
                    } else {
                        fitted = refined
                    }
                    if fitted.prepared.bytes == base.bytes {
                        reason = "Quantisation retained the original latent values."
                    } else {
                        patch = fitted.bytes
                        if vi == 0 {
                            simultaneous[slot] = 1
                            for i in local { overlap[i,default:0] += 1 }
                        }
                        let box = held.indices.filter { id in
                            var index = cell(held[id])
                            for axis in 0..<3 {
                                let coord = index % side
                                if coord < lower[axis] || coord >= upper[axis] { return false }
                                index /= side
                            }
                            return true
                        }
                        inBox = box.count
                        if study && !box.isEmpty {
                            let separate = try fit(variant)
                            let changed = gains.indices.map { (mask & (UInt32(1)<<$0)) != 0 ? gains[$0] : 0 }
                            let rest = zip(gains,changed).map(-)
                            func prediction(_ id:Int,_ patch:DoorPatch) -> V3 {
                                guard cells.contains(cell(held[id])) else { return basePredicted[id] }
                                let i = held[id], p = world(i), n = faces[i].normal
                                return patch.prepared.decode(p,n,changed)+base.decode(p,n,rest)
                            }
                            func patched(_ id:Int) -> V3 { prediction(id,fitted) }
                            func independent(_ id: Int) -> V3 {
                                let i = held[id]
                                return separate.decode(world(i),faces[i].normal,gains)
                            }
                            let boxTruth = box.map { truth[$0] }
                            boxFitted = ReferenceError(box.map(patched),reference:boxTruth)
                            if refinement != nil {
                                boxUnrefined = ReferenceError(box.map { prediction($0,ordinary) },reference:boxTruth)
                            }
                            if balance != nil {
                                boxBeforeBalance = ReferenceError(box.map { prediction($0,refined) },reference:boxTruth)
                            }
                            boxDedicated = ReferenceError(box.map(independent),reference:boxTruth)
                            if !local.isEmpty {
                                let expected = local.map { truth[$0] }
                                adjusted = ReferenceError(local.map(patched),reference:expected)
                                dedicated = ReferenceError(local.map(independent),reference:expected)
                                fixed = ReferenceError(local.map { basePredicted[$0] },reference:expected)
                            }
                        }
                    }
                }
                if patch.isEmpty { lower = [0,0,0]; upper = lower; mask = 0 }
                let passed: Bool?
                if let a = boxFitted?.relativeMSE, let b = boxDedicated?.relativeMSE { passed = a <= 1.1*b }
                else { passed = nil }
                table.append(LightRow(group:gi,variant:vi+1,groupName:g.name,baseName:g.base,
                    variantName:v.name,mask:mask,lower:lower,upper:upper,patch:patch))
                endpoints.append(.init(group:g.name,variant:v.name,changedCells:cells.count,heldOutActive:local.count,
                    heldOutInBox:inBox,patchBytes:patch.count,lowerCell:lower,upperExclusive:upper,
                    affectedLayers:gains.indices.filter { mask & (UInt32(1)<<$0) != 0 },
                    fitted:adjusted,dedicated:dedicated,baseOnly:fixed,boxFitted:boxFitted,boxDedicated:boxDedicated,
                    boxUnrefined:boxUnrefined,refinement:refinement,
                    boxBeforeBalance:boxBeforeBalance,balance:balance,
                    meetsProposedLimit:passed,skipped:reason))
                progress(rankingSteps+slot+1,steps)
            }
        }
        let file = try LightRow.pack(base:base,groups:geometry.groups.count,rows:table)
        let state = try StateField(file)
        func decode(_ field: StateField,_ weights: [Float]) -> [V3] {
            held.map { field.decode(world($0),faces[$0].normal,gains,weights) }
        }
        func elapsed(_ start: UInt64) -> Double { Double(DispatchTime.now().uptimeNanoseconds-start)/1e6 }
        var poses = [GeometryStudy.Pose]()
        if study {
            for i in table.indices where !table[i].patch.isEmpty {
                for t: Float in [0,0.25,0.5,0.75,1] {
                    try Task.checkCancellation()
                    var weights = zero
                    weights[i] = t
                    let actual: [V3]
                    if t == 0 { actual = baseTruth }
                    else if t == 1 { actual = endpointTruth[i] }
                    else {
                        let reference = try sample(weights,held)
                        actual = held.indices.map { mixed(reference,$0) }
                    }
                    let ideal = held.indices.map { baseTruth[$0]*(1-t)+endpointTruth[i][$0]*t }
                    let start = DispatchTime.now().uptimeNanoseconds
                    let decoded = decode(state,weights)
                    let decodeMS = elapsed(start)
                    let preparation = DispatchTime.now().uptimeNanoseconds
                    let latent = try StateField(file,latent:weights)
                    let prepareMS = elapsed(preparation)
                    weights[i] = t > 0 ? 1 : 0
                    let latStart = DispatchTime.now().uptimeNanoseconds
                    let alternative = decode(latent,weights)
                    let latentMS = elapsed(latStart)
                    poses.append(.init(variant:i,fraction:t,decoded:ReferenceError(decoded,reference:actual),
                        latent:ReferenceError(alternative,reference:actual),tracedBlend:ReferenceError(ideal,reference:actual),
                        baseOnly:ReferenceError(basePredicted,reference:actual),decodeMS:decodeMS,latentMS:latentMS,prepareMS:prepareMS))
                }
            }
        }
        var crossing: GeometryStudy.Overlap?
        if study && geometry.groups.count > 1 {
            let ids = held.indices.filter { overlap[$0,default:0] > 1 }
            let enabled = simultaneous.indices.filter { simultaneous[$0] > 0 }
            if !ids.isEmpty {
                let truth = try sample(simultaneous,ids.map { held[$0] })
                let reference = ids.indices.map { mixed(truth,$0) }
                let full = decode(state,simultaneous)
                let latent = decode(try StateField(file,latent:simultaneous),simultaneous)
                func error(_ predictions: [V3]) -> ReferenceError { ReferenceError(ids.map { predictions[$0] },reference:reference) }
                crossing = .init(selectedRows:enabled,affected:ids.count,ordered:error(full),latent:error(latent),baseOnly:error(basePredicted))
            } else {
                crossing = .init(selectedRows:enabled,affected:0,ordered:nil,latent:nil,baseOnly:nil)
            }
        }
        let correction = try (corrections || jointCorrections) ? StateCorrections.fit(state,geometry:geometry,rows:table,
            rays:rays,train:train,held:held,gains:gains,study:study,joint:jointCorrections) : nil
        correctionBytes = correction?.bytes.isEmpty == false ? correction?.bytes : nil
        let names = state.names
        measuredOverlaps = (correction?.study.checks ?? []).compactMap { check in
            guard check.first != check.second, check.firstWeight == 1, check.secondWeight == 1,
                  check.thirdWeight == nil || check.thirdWeight == 1 else { return nil }
            var indices = [check.first,check.second]
            if let third = check.third { indices.append(third) }
            var weights = zero
            for index in indices { weights[index] = 1 }
            return MeasuredOverlap(name:indices.map { names[$0] }.joined(separator:" + "),weights:weights,
                orderedMSE:check.ordered.relativeMSE,correctedMSE:check.corrected.relativeMSE,
                receivers:check.receivers,worsened:check.worsenedReceivers)
        }
        self.geometry = geometry
        field = state
        exposure = exp2(Float(project["exposure"]))
        traceRays = rays
        let inputs = try PoseInputs(project: project, field: file, corrections: correctionBytes)
        report = GeometryStudy(baseBytes:base.bytes.count,totalBytes:file.count,tableBytes:144*variants,
                               preparedBytes:state.prepared.count,heldOut:held.count,lamps:gains,
                               endpoints:endpoints,poses:poses,overlap:crossing,corrections:correction?.study,
                               conditioning:conditioning,poseInputs:inputs)
    }

    public func preview(weights: [Float], latent: Bool = false,corrected:Bool = false) throws -> Comparison {
        if corrected && (latent || correctionBytes == nil) { throw StudioError("Bake corrections and select output blending.") }
        let valid = try field.checked(weights)
        let scene = try geometry.scene(valid)
        let state = try latent ? StateField(field.file,latent:weights) : field
        let amounts: [Float] = latent ? weights.map { $0 > 0 ? 1 : 0 } : weights
        var mesh = Mesh()
        func draw(_ f: Triangle, _ color: V3) {
            mesh.triangle((f.a-0.5)*1.86,(f.b-0.5)*1.86,(f.c-0.5)*1.86,color)
        }
        for (index,f) in geometry.queries.enumerated() {
            if index.isMultiple(of:256) { try Task.checkCancellation() }
            let rgb = state.decode(scene.origin+f.center*scene.extent,f.normal,report.lamps,amounts,corrections:corrected ? correctionBytes : nil)
            let lit = (exposure*rgb+0.032)*f.color
            draw(f,lit/(1+lit))
        }
        for f in scene.surfaces where geometry.groupByNode[f.node] != nil { draw(f,f.color*0.55) }
        return .init(surfaces:[mesh],results:[],extent:scene.extent,count:geometry.queries.count,
                     boundaryCount:overlapCount,sceneTriangles:scene.surfaces.count)
    }

    public func export(to folder: URL) throws {
        let fm = FileManager.default
        guard !fm.fileExists(atPath:folder.path) else { throw StudioError("Choose a new lighting states folder.") }
        let temp = folder.deletingLastPathComponent().appendingPathComponent(".states-"+UUID().uuidString)
        try fm.createDirectory(at:temp,withIntermediateDirectories:false)
        defer { try? fm.removeItem(at:temp) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys,.prettyPrinted,.withoutEscapingSlashes]
        try bytes.write(to:temp.appendingPathComponent("States.nlight"))
        try correctionBytes?.write(to:temp.appendingPathComponent("States.nlrc"))
        try layerNameBytes?.write(to:temp.appendingPathComponent("States."+LightNames.fileExtension))
        try encoder.encode(report).write(to:temp.appendingPathComponent("Report.json"))
        try Engine.exportDecoders(to:temp)
        try Task.checkCancellation()
        try fm.moveItem(at:temp,to:folder)
    }
}
