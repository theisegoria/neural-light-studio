import SwiftUI
import StudioKit

private enum EndpointFit: Hashable, Sendable {
    case standard, refine, balance, condition
}

/// Group edits stay local to the sheet until Apply. The viewport and export
/// use the same fitted file and every new preview only changes its weights.
struct GeometryStateEditor: View {
    let document: StudioDocument
    let parentUndo: UndoManager?
    let initial: Project
    @Environment(\.dismiss) private var dismiss
    @State private var source: Project
    @State private var nodes = [LightMeshNode]()
    @State private var groups = [LightStateGroup]()
    @State private var selection = 0
    @State private var result: GeometryBake?
    @State private var fitCorrections = false
    @State private var jointCorrections = false
    @State private var endpointFit = EndpointFit.standard
    @State private var requireEndpoints = false
    @State private var issue: String?
    @State private var job: Task<Void,Never>?
    @State private var training = LightTraining()
    @State private var finished: FinishedBake?
    @State private var closing: Closing?
    private enum Closing { case cancel, apply }
    @State private var run = UUID()
    @State private var completed = 0
    @State private var output: URL?
    @State private var fetching = true
    @State private var changedSample = false

    init(document: StudioDocument,undo: UndoManager?) {
        self.document = document
        parentUndo = undo
        initial = document.project
        _source = State(initialValue:document.project)
        _groups = State(initialValue:document.project.stateGroups ?? [])
    }

    private var count: Int { groups.reduce(0) { $0+$1.variants.count } }
    private var fitSteps: Int { endpointFit == .condition ? count * 2 : count }
    private var draft: Project {
        var p = source
        p.stateGroups = groups.isEmpty ? nil : groups
        return p
    }

    var body: some View {
        VStack(spacing:0) {
            HStack {
                Label("Geometry states",systemImage:"square.3.layers.3d").font(.headline)
                Spacer()
                Text(source.inputName ?? String(localized:"Built-in room")).foregroundStyle(.secondary)
                Menu("Try an example") {
                    Button("Try door and shutter") { loadExample("Shutters") }
                    Button("Door, shutter and sliding screen") { loadExample("Screen") }
                    Button("Sliding screen with four lights") { loadExample("ScreenRig") }
                    Button("Gallery with a ceiling baffle") { loadExample("Gallery") }
                }.fixedSize().disabled(fetching || job != nil)
            }.padding(16)
            Divider()
            HStack(spacing:0) {
                ScrollView {
                    VStack(alignment:.leading,spacing:12) {
                        if fetching { ProgressView() }
                        else if nodes.count < 2 {
                            Text("Import a glTF scene with at least two mesh nodes or try the example. Keep at least one receiver stationary.")
                                .foregroundStyle(.secondary)
                        } else {
                            Picker("Endpoint fit",selection:$endpointFit) {
                                Text("Standard fit").tag(EndpointFit.standard)
                                Text("Refine endpoints").tag(EndpointFit.refine)
                                Text("Balance endpoints").tag(EndpointFit.balance)
                                Text("Condition decoder").tag(EndpointFit.condition)
                            }.pickerStyle(.menu)
                            Toggle("Require passing endpoints to export", isOn: $requireEndpoints)
                            if endpointFit == .refine {
                                Text("Try a second fit for each variant without adding grid nodes. Check held-out error before export.")
                                    .font(.caption).foregroundStyle(.secondary)
                            } else if endpointFit == .balance {
                                Text("Refine first, then balance improved endpoints across light layers at unit gain. Check held-out error before export.")
                                    .font(.caption).foregroundStyle(.secondary)
                            } else if endpointFit == .condition {
                                Text("Train with the base and the pose that changes lighting most. This traces each variant again. Check every pose before export.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Toggle("Fit lighting corrections",isOn:$fitCorrections)
                                .help("Trace midpoints, pairs and triples. Export a separate correction file.")
                            if fitCorrections {
                                Toggle("Fit overlapping poses together", isOn: $jointCorrections)
                                    .padding(.leading, 16)
                                if jointCorrections {
                                    Text("Trace more poses and give extra weight to blocked light paths. Check the result before exporting.")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            groupPicker
                            if groups.indices.contains(selection) {
                                LightGroupForm(group:$groups[selection],nodes:nodes,
                                    taken:Set(groups.indices.filter { $0 != selection }.flatMap { groups[$0].nodeIndices }),
                                    count:count).id(selection)
                            }
                        }
                    }.padding(14)
                }.frame(width:315).disabled(job != nil)
                Divider()
                VStack(alignment:.leading,spacing:12) {
                    if let result {
                        GeometryStage(bake:result,groups:result.groups)
                    } else if job != nil {
                        Spacer()
                        if completed >= fitSteps && fitCorrections && jointCorrections {
                            ProgressView("Fitting corrections and checking poses…")
                        } else if completed >= fitSteps {
                            ProgressView("Checking held-out poses…")
                        } else if endpointFit == .condition && completed < count {
                            ProgressView("Comparing lighting changes…",value:Double(completed),total:Double(fitSteps))
                        } else {
                            ProgressView("Tracing geometry and fitting patches…",value:Double(completed),total:Double(max(1,fitSteps)))
                        }
                        Spacer()
                    } else {
                        ContentUnavailableView("Compare lighting variants",systemImage:"door.left.hand.open",
                            description:Text("Set a pivot and one or more poses. Fit the base once, then preview each group independently."))
                    }
                    if let issue { Text(verbatim:issue).foregroundStyle(.orange).textSelection(.enabled).lineLimit(4) }
                    if let result, requireEndpoints && !result.passesEndpointChecks {
                        Label("Check the active poses and lighting. Some errors exceed the target or could not be measured.",
                              systemImage:"exclamationmark.triangle")
                            .font(.caption).foregroundStyle(.orange).fixedSize(horizontal:false,vertical:true)
                    }
                    if changedSample {
                        Text("Apply will replace the current scene with the example. Undo restores it.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    HStack {
                        if job != nil {
                            ProgressView().controlSize(.small)
                            Button("Stop") { cancel() }
                        } else {
                            Button("Bake variants") { fit() }.disabled(groups.isEmpty || fetching)
                            if let result {
                                Button("Export states…") { save(result) }
                                    .disabled(!canExport(result))
                            }
                        }
                        Spacer()
                        if let output {
                            Button("Show export") { NSWorkspace.shared.activateFileViewerSelecting([output]) }
                        }
                    }
                }.frame(maxWidth:.infinity,maxHeight:.infinity).padding(14)
            }
            Divider()
            HStack {
                Text("Pivots and offsets use world metres. Y points up.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { close(.cancel) }.keyboardShortcut(.cancelAction)
                Button("Apply") { close(.apply) }.keyboardShortcut(.defaultAction)
                    .disabled(job != nil || fetching || draft == initial)
            }.padding(16)
        }.frame(width:880,height:600)
        // While the sheet is open the window can't close. Quitting has to wait for it as well.
        .presentationPreventsAppTermination(isTraining || holdsResult ? true : nil)
        .confirmationDialog(isTraining ? "Stop the training that is running?" : "Close without exporting the lighting states?",
                            isPresented:Binding(get:{ closing != nil },set:{ if !$0 { closing = nil } }),presenting:closing) { way in
            if isTraining {
                Button("Stop Training",role:.destructive) { finish(way) }
                Button("Keep Training",role:.cancel) {}
            } else {
                if let result, canExport(result) { Button("Export…") { save(result,then:way) } }
                Button("Discard",role:.destructive) { finish(way) }
                Button("Cancel",role:.cancel) {}
            }
        } message: { _ in
            Text(isTraining ? "The training stops, and its progress is lost." : "The baked states are only in this sheet and are lost when it closes.")
        }
        .task { await loadNodes(source) }
        .onChange(of:fitCorrections) { cancel(); result = nil; output = nil; issue = nil }
        .onChange(of:jointCorrections) { cancel(); result = nil; output = nil; issue = nil }
        .onChange(of:endpointFit) { cancel(); result = nil; output = nil; issue = nil }
        .onChange(of:groups) { cancel(); result = nil; output = nil; issue = nil }
        .onDisappear { cancel() }
    }

    private var groupPicker: some View {
        VStack(alignment:.leading,spacing:8) {
            HStack {
                Button("Add group",systemImage:"plus") {
                    let assigned = Set(groups.flatMap(\.nodeIndices))
                    guard let node = nodes.first(where:{ !assigned.contains($0.id) }) else { return }
                    let n = (1...65).first { i in !groups.contains { $0.name == "Group \(i)" } } ?? 1
                    groups.append(.init(name:"Group \(n)",base:"Base",nodeIndices:[node.id],
                                        pivotMeters:node.lower,variants:[.init(name:"Open",yawDegrees:90)]))
                    selection = groups.count-1
                }.disabled(count >= 64 || Set(groups.flatMap(\.nodeIndices)).count >= nodes.count-1)
                Spacer()
                if groups.indices.contains(selection) {
                    Button("Remove group",systemImage:"trash") {
                        groups.remove(at:selection)
                        selection = max(0,selection-1)
                    }.labelStyle(.iconOnly)
                }
            }
            if !groups.isEmpty {
                Picker("Group",selection:$selection) {
                    ForEach(groups.indices,id:\.self) { i in Text(verbatim:"\(i+1) · \(groups[i].name)").tag(i) }
                }
                if groups.count > 1 {
                    HStack {
                        Button("Move earlier") { groups.swapAt(selection,selection-1); selection -= 1 }.disabled(selection <= 0)
                        Button("Move later") { groups.swapAt(selection,selection+1); selection += 1 }.disabled(selection+1 >= groups.count)
                    }.controlSize(.small)
                    Text("Later groups blend last where patches overlap.").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func loadNodes(_ project: Project) async {
        fetching = true
        defer { fetching = false }
        do {
            let list = try await Task.detached { try project.meshNodes() }.value
            guard !Task.isCancelled else { return }
            source = project
            nodes = list
            groups = project.stateGroups ?? []
            selection = 0
            result = nil
            issue = nil
        } catch { if project.input != nil { issue = error.localizedDescription } }
    }

    private func loadExample(_ name: String) {
        do {
            guard let url = Bundle.main.url(forResource:name,withExtension:Studio.projectExtension) else {
                throw StudioError(String(localized:"Example project unavailable."))
            }
            let example = try Project.read(Data(contentsOf:url))
            Task {
                await loadNodes(example)
                changedSample = source.input != initial.input
                if source == example {
                    fitCorrections = name != "Shutters"
                    jointCorrections = false
                    endpointFit = name == "Gallery" ? .balance : (name == "ScreenRig" ? .refine : .standard)
                }
            }
        } catch { issue = error.localizedDescription }
    }

    private var isTraining: Bool { TrainingGuard.shared.asks(in:document) }
    private var holdsResult: Bool { result != nil && finished?.asks() == true }
    private func canExport(_ bake: GeometryBake) -> Bool { !requireEndpoints || bake.passesEndpointChecks }

    private func close(_ way: Closing) {
        if isTraining || holdsResult { closing = way } else { finish(way) }
    }

    private func finish(_ way: Closing) {
        switch way {
        case .cancel: dismiss()
        case .apply: apply()
        }
    }

    private func cancel() {
        run = UUID()
        training.ended()
        job?.cancel()
        job = nil
    }

    private func fit() {
        cancel()
        let id = run, p = draft, corrected = fitCorrections, fit = endpointFit
        let joint = corrected && jointCorrections
        result = nil
        issue = nil
        output = nil
        completed = 0
        training.began(in:document,byPerson:true) { cancel() }
        job = Task {
            defer { if id == run { training.ended() } }
            let start = ContinuousClock.now
            let task = Task.detached(priority:.userInitiated) {
                try GeometryBake(p,corrections:corrected,refineEndpoints:fit == .refine,
                                 balanceEndpoints:fit == .balance,conditionDecoder:fit == .condition,
                                 jointCorrections:joint) { done,_ in
                    Task { @MainActor in if run == id { completed = max(completed,done) } }
                }
            }
            do {
                let bake = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
                guard id == run else { return }
                result = bake
                finished = FinishedBake(took:ContinuousClock.now-start)
            } catch {
                guard id == run else { return }
                issue = error.localizedDescription
            }
            job = nil
        }
    }

    private func save(_ bake: GeometryBake,then way: Closing? = nil) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Lighting states"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let id = run
        job = Task {
            let task = Task.detached { try bake.export(to:url) }
            do {
                try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
                guard id == run else { return }
                output = url
                finished?.markExported()
                if let way { finish(way) }
            } catch {
                guard id == run else { return }
                issue = error.localizedDescription
            }
            job = nil
        }
    }

    private func apply() {
        guard document.project == initial else {
            issue = String(localized:"The scene changed. Close and reopen the state editor.")
            return
        }
        do {
            let next = draft
            _ = try next.encoded()
            document.change(next,undo:parentUndo,name:"Edit geometry states")
            if document.project == next { dismiss() }
            else { issue = document.historyIssue }
        } catch { issue = error.localizedDescription }
    }
}

private struct LightGroupForm: View {
    @Binding var group: LightStateGroup
    let nodes: [LightMeshNode]
    let taken: Set<Int>
    let count: Int

    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            TextField("Group name",text:$group.name)
            TextField("Base pose",text:$group.base)
            Text("Mesh nodes").font(.headline)
            ForEach(nodes) { node in
                Toggle(isOn:Binding(get:{group.nodeIndices.contains(node.id)},set:{on in
                    group.nodeIndices.removeAll { $0 == node.id }
                    if on { group.nodeIndices.append(node.id) }
                })) { Text(verbatim:"\(node.id) · \(node.name)") }
                    .toggleStyle(.checkbox).disabled(taken.contains(node.id))
            }
            Text("Pivot (m)").font(.headline)
            xyz($group.pivotMeters)
            Button("Use lower bound") {
                if let first = nodes.first(where:{ group.nodeIndices.contains($0.id) }) { group.pivotMeters = first.lower }
            }.disabled(group.nodeIndices.isEmpty).controlSize(.small)
            ForEach(group.variants.indices,id:\.self) { i in
                Divider()
                HStack {
                    TextField("Variant name",text:$group.variants[i].name)
                    Button("Remove variant",systemImage:"minus.circle") { group.variants.remove(at:i) }
                        .labelStyle(.iconOnly).disabled(group.variants.count == 1)
                }
                HStack {
                    Text("Yaw")
                    Slider(value:$group.variants[i].yawDegrees,in:-180...180,step:1) { Text("Yaw") }.labelsHidden()
                    Text(verbatim:"\(group.variants[i].yawDegrees.formatted())°").monospacedDigit()
                }
                Text("Offset (m)").font(.callout)
                xyz($group.variants[i].offsetMeters)
            }
            Button("Add variant",systemImage:"plus") {
                let n = (1...65).first { i in !group.variants.contains { $0.name == "Pose \(i)" } } ?? 1
                group.variants.append(.init(name:"Pose \(n)",yawDegrees:45))
            }.disabled(count >= 64)
        }.textFieldStyle(.roundedBorder)
    }

    private func xyz(_ v: Binding<SIMD3<Float>>) -> some View {
        HStack {
            TextField("X",value:v.x,format:.number)
            TextField("Y",value:v.y,format:.number)
            TextField("Z",value:v.z,format:.number)
        }.monospacedDigit()
    }
}

private struct GeometryStage: View {
    let bake: GeometryBake
    let groups: [LightStateGroup]
    @State private var weights: [Float]
    @State private var latent = false
    @State private var corrected = false
    @State private var showOverlaps = false
    @State private var showEndpoints = false
    @State private var inspectPose = false
    @State private var revision = 0
    @State private var mesh: Mesh?
    @State private var camera = Camera()
    @State private var start: Camera?
    @State private var error: String?

    init(bake: GeometryBake,groups: [LightStateGroup]) {
        self.bake = bake
        self.groups = groups
        _weights = State(initialValue:Array(repeating:0,count:bake.patchSizes.count))
        _corrected = State(initialValue:bake.correctionBytes != nil)
    }

    private struct Frame: Hashable {
        let weights: [Float]
        let latent, corrected: Bool
    }

    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            ZStack {
                Color.black
                if let mesh {
                    Viewport(mesh:mesh,revision:revision,camera:camera) { error = $0 }
                        .accessibilityLabel("Geometry lighting preview")
                        .gesture(DragGesture().onChanged { event in
                            let anchor = start ?? camera
                            start = anchor
                            camera.yaw = anchor.yaw + event.translation.width*0.008
                            camera.pitch = min(1.55,max(-1.55,anchor.pitch+event.translation.height*0.008))
                        }.onEnded { _ in start = nil })
                        .onTapGesture(count:2) { camera = Camera() }
                } else { ProgressView() }
            }.clipShape(RoundedRectangle(cornerRadius:12)).frame(minHeight:195)
            .overlay(alignment:.topTrailing) {
                Button("Inspect pose…", systemImage: "scope") { inspectPose = true }
                    .buttonStyle(.borderedProminent).controlSize(.small).padding(10)
            }
            HStack {
                Toggle("Blend latents",isOn:$latent)
                if let extra = bake.correctionBytes {
                    Toggle("Use corrections",isOn:$corrected).disabled(latent)
                        .help("The correction file applies to output blending only.")
                    Spacer()
                    Text(verbatim:"\(bake.bytes.count) + \(extra.count) B").monospacedDigit()
                } else {
                    Spacer()
                    Text(verbatim:"\(bake.baseBytes) → \(bake.bytes.count) B").monospacedDigit()
                }
            }
            ScrollView {
                VStack(alignment:.leading,spacing:10) {
                    ForEach(groups.indices,id:\.self) { i in
                        let offset = groups.prefix(i).reduce(0) { $0+$1.variants.count }
                        Text(verbatim:groups[i].name+" · "+groups[i].base).font(.headline)
                        ForEach(groups[i].variants.indices,id:\.self) { v in
                            let row = offset+v
                            if weights.indices.contains(row) {
                                HStack {
                                    Text(verbatim:groups[i].variants[v].name).lineLimit(1).frame(width:95,alignment:.leading)
                                    Slider(value:Binding(get:{weights[row]},set:{ value in
                                        for j in groups[i].variants.indices { weights[offset+j] = row == offset+j ? value : 0 }
                                    }),in:0...1) { Text(verbatim:groups[i].variants[v].name) }.labelsHidden()
                                    Text(weights[row],format:.percent.precision(.fractionLength(0))).monospacedDigit().frame(width:42)
                                    if bake.patchSizes[row] == 0 {
                                        Text("No patch").foregroundStyle(.secondary)
                                    } else {
                                        Text(verbatim:"\(bake.patchSizes[row]) B").monospacedDigit()
                                        if let passed = bake.endpointChecks[row] {
                                            Image(systemName:passed ? "checkmark.circle":"exclamationmark.triangle")
                                                .foregroundStyle(passed ? Color.green:Color.orange)
                                                .accessibilityLabel(passed ? Text("Within endpoint target") : Text("Endpoint error above target"))
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }.frame(height:150)
            HStack {
                Text("Overlap samples")
                Text(verbatim:String(bake.overlapCount)).monospacedDigit()
                if bake.requestedConditioning || !bake.endpointComparisons.isEmpty {
                    Button("Endpoint results") { showEndpoints = true }
                        .popover(isPresented:$showEndpoints) {
                            EndpointResults(bake:bake)
                        }
                }
                if !bake.measuredOverlaps.isEmpty {
                    Button("Measured overlaps") { showOverlaps = true }
                        .popover(isPresented:$showOverlaps) {
                            OverlapResults(rows:bake.measuredOverlaps) { pose in
                                weights = pose
                                latent = false
                                corrected = true
                                showOverlaps = false
                            }
                        }
                }
                if let error { Text(verbatim:error).foregroundStyle(.orange) }
            }.font(.caption)
        }
        .sheet(isPresented: $inspectPose) {
            PoseInspectionSheet(bake: bake, weights: weights,
                                method: latent ? .latent : corrected ? .corrected : .ordered)
        }
        .task(id:Frame(weights:weights,latent:latent,corrected:corrected)) {
            let values = weights, alternative = latent, applyCorrections = corrected && !latent
            do {
                try await Task.sleep(for:.milliseconds(25))
                let task = Task.detached(priority:.userInitiated) { try bake.preview(weights:values,latent:alternative,corrected:applyCorrections) }
                let view = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
                try Task.checkCancellation()
                mesh = view.surfaces.first
                revision += 1
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}

private struct EndpointResults: View {
    let bake: GeometryBake

    var body: some View {
        let rows = bake.endpointComparisons
        VStack(alignment:.leading,spacing:10) {
            Text("Endpoint results").font(.headline)
            Text("Held-out relative MSE over each full box. Pass zero keeps the input to that stage.")
                .foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment:.leading,spacing:12) {
                    if bake.requestedConditioning {
                        if let pose = bake.decoderPose {
                            LabeledContent("Decoder pose",value:pose)
                        } else {
                            Text("No pose changed lighting enough for joint training. Kept the standard base.")
                                .foregroundStyle(.secondary)
                        }
                        if let fitted = bake.baseFittedMSE, let dedicated = bake.baseDedicatedMSE {
                            LabeledContent("Base pose",value:fitted.formatted(.number.precision(.significantDigits(1...5))))
                            LabeledContent("Dedicated bake",value:dedicated.formatted(.number.precision(.significantDigits(1...5))))
                            if bake.baseMeetsTarget == false {
                                Label("Base error above target",systemImage:"exclamationmark.triangle").foregroundStyle(.orange)
                            }
                        } else {
                            Text("Base relative error is unavailable at these gains.").foregroundStyle(.secondary)
                        }
                        Divider()
                    }
                    ForEach(rows) { row in
                        VStack(alignment:.leading,spacing:4) {
                            Text(verbatim:row.name).font(.headline)
                            LabeledContent("Selected pass",value:String(row.selectedPass))
                            if let pass = row.balancePass {
                                LabeledContent("Balance pass",value:String(pass))
                            }
                            LabeledContent("Receivers",value:String(row.receivers))
                            LabeledContent("Original",value:row.initial.formatted(.number.precision(.significantDigits(1...5))))
                            if let before = row.beforeBalance {
                                LabeledContent("Before balance",value:before.formatted(.number.precision(.significantDigits(1...5))))
                            }
                            LabeledContent("Final",value:row.final.formatted(.number.precision(.significantDigits(1...5))))
                            LabeledContent("Dedicated bake",value:row.dedicated.formatted(.number.precision(.significantDigits(1...5))))
                            if row.final > min(row.initial,row.beforeBalance ?? row.initial) {
                                Label("Error increased",systemImage:"arrow.up.right").foregroundStyle(.orange)
                            }
                            if row.meetsTarget {
                                Label("Within endpoint target",systemImage:"checkmark.circle")
                            } else {
                                Label("Endpoint error above target",systemImage:"exclamationmark.triangle").foregroundStyle(.orange)
                            }
                        }.monospacedDigit()
                        Divider()
                    }
                }
            }
        }.frame(width:380,height:380).padding()
    }
}

private struct OverlapResults: View {
    let rows: [GeometryBake.MeasuredOverlap]
    let replay: ([Float]) -> Void

    private func metric(_ value: Double?) -> String {
        value?.formatted(.number.precision(.significantDigits(1...5))) ?? "—"
    }

    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            Text("Measured overlaps").font(.headline)
            Text("Held-out relative MSE at full weight. Lower is better.").foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment:.leading,spacing:12) {
                    ForEach(rows, id:\.weights) { row in
                        VStack(alignment:.leading,spacing:4) {
                            Text(verbatim:row.name).font(.headline)
                            LabeledContent("Ordered",value:metric(row.orderedMSE))
                            LabeledContent("Corrected",value:metric(row.correctedMSE))
                            LabeledContent("Receivers with higher error",value:"\(row.worsened) / \(row.receivers)")
                            Button("Preview pose") { replay(row.weights) }.accessibilityHint(Text(verbatim:row.name))
                        }
                        .monospacedDigit()
                        Divider()
                    }
                }
            }
        }.frame(width:380,height:350).padding()
    }
}
