import SwiftUI
import StudioKit
import UniformTypeIdentifiers

private enum Desk: String, CaseIterable, Identifiable {
    case scene = "Scene", sample = "Sample", train = "Train", compare = "Compare", export = "Export", door = "Door"
    var id: String { rawValue }
    var index: Int { Self.allCases.firstIndex(of: self) ?? 0 }
    var symbol: String { ["cube","square.grid.3x3","chart.xyaxis.line","rectangle.split.2x1","square.and.arrow.up","door.left.hand.open"][index] }
}

struct Editor: View {
    let document: StudioDocument
    @Environment(\.undoManager) private var undo
    @Environment(\.appearsActive) private var active
    @State private var desk = Desk.compare
    @State private var report: Comparison?
    @State private var revision = 0
    @State private var mode = 0
    @State private var left = 1
    @State private var right = 3
    @State private var wipe = 0.5
    @State private var markers = false
    @State private var cpuReference = false
    @State private var profileGPU = false
    @State private var door: DoorBake?
    @State private var doorWeight = 0.5
    @State private var latent = false
    @State private var camera = Camera()
    @State private var dragStart: Camera?
    @SceneStorage("showInspector") private var inspector = true
    @State private var importing = false
    @State private var editingStates = false
    @State private var failure: String?
    @State private var output: URL?
    @State private var job: Task<Void,Never>?
    @State private var training = LightTraining()
    @State private var runID = UUID()
    @State private var loss: [Float] = []
    @State private var progress: Double = 0
    @State private var status = ""
    @AppStorage("metrics") private var showMetrics = true
    @AppStorage("hints") private var hints = true

    private var selectedDesk: Binding<Desk?> { Binding(get: {desk},set: { if let value = $0 { desk = value } }) }
    private let methods = ["Reference","Neural field","SH order 2","SH 2 + visibility","SH order 1","Error"]
    private let displayModes = ["Split","Neural","Probes","Reference","Error"]
    // The split menu also offers Reference, Neural and Error. The dedicated
    // Probes tab must still show a probe and report that probe's timing.
    private var probe: Int { (2...4).contains(right) ? right : 3 }
    private var singleMethod: Int { [1, 1, probe, 0, 5][mode] }
    private var baseline: Binding<Int> {
        Binding(get: { mode == 2 ? probe : right }, set: { right = $0 })
    }

    private var currentComparison: Comparison? {
        guard let report, desk == .compare || desk == .train || desk == .export,
              report.matches(document.project, mark: desk == .compare && markers,
                             cpuReference: desk == .compare && cpuReference,
                             profileGPU: desk == .compare && profileGPU) else { return nil }
        return report
    }

    var body: some View {
        NavigationSplitView {
            List(selection: selectedDesk) {
                Section("Workspaces") {
                    ForEach(Desk.allCases) { item in
                        Label(LocalizedStringKey(item.rawValue),systemImage:item.symbol).tag(item)
                    }
                }
            }.listStyle(.sidebar).navigationSplitViewColumnWidth(min:150,ideal:Theme.Size.sidebar,max:235)
        } detail: {
            VStack(spacing: 0) {
                if let failure { problem(failure) }
                stage
                if desk == .compare && showMetrics { results }
                if desk == .train {
                    chart
                    KeptModelNote(project:document.project).padding(.horizontal,Theme.Spacing.content)
                }
                if desk == .export { exportRow }
                if desk == .door, let door { doorControls(door) }
                Divider()
                statusBar
            }
            .inspector(isPresented: $inspector) {
                Controls(document: document, workspace: desk.rawValue, extent: report?.extent,
                         baseline: baseline, markers: $markers, cpuReference: $cpuReference)
                    .inspectorColumnWidth(min: 250,ideal:250,max:330)
            }
        }
        .navigationTitle(Studio.name)
        .navigationSubtitle(document.project.inputName ?? String(localized:"Indirect light"))
        .toolbar {
            tools
        }
        .background { menuShortcuts.hidden() }
        .fileImporter(isPresented: $importing, allowedContentTypes: [UTType(filenameExtension: "gltf") ?? .data]) { result in
            switch result {
            case .success(let url): Task { await load(url) }
            case .failure(let error): failure = error.localizedDescription
            }
        }
        .onChange(of: document.project,initial:true) { run() }
        .sheet(isPresented:$editingStates) {
            GeometryStateEditor(document:document,undo:undo)
        }
        .onChange(of: desk) { run() }
        .onChange(of: markers) { run() }
        .onChange(of: profileGPU) { run() }
        .onChange(of: cpuReference) { run() }
        .onDisappear { cancel() }
        .onReceive(NotificationCenter.default.publisher(for:.studioWorkspace)) { event in
            guard active, let index = event.object as? Int, Desk.allCases.indices.contains(index) else { return }
            desk = Desk.allCases[index]
        }
        .tint(Theme.accent)
    }

    @ToolbarContentBuilder private var tools: some ToolbarContent {
        ToolbarItemGroup(placement:.primaryAction) {
            if desk == .compare {
                // Five segments leave no room for the other buttons in a narrow window.
                Picker("Display", selection:$mode) {
                    ForEach(displayModes, id:\.self) { title in
                        Text(LocalizedStringKey(title)).tag(displayModes.firstIndex(of:title) ?? 0)
                    }
                }.pickerStyle(.menu).labelsHidden().fixedSize()
            }
            primaryAction.primaryStudioAction()
            StudioHistoryButton(document:document)
            GameLinkButton(document:document)
            Menu("More", systemImage:"ellipsis.circle") { moreItems }
            Button("Inspector", systemImage:"sidebar.right") { inspector.toggle() }
        }
    }

    @ViewBuilder private var primaryAction: some View {
        switch desk {
        case .scene:
            Button("Import…", systemImage:"square.and.arrow.down") { importing = true }
                .labelStyle(.titleAndIcon).keyboardShortcut("i",modifiers:[.command,.shift])
        case .sample, .train:
            Button(LocalizedStringKey(desk == .sample ? "Sample" : "Start Run")) { run(force:true) }
                .keyboardShortcut(.return, modifiers:.command).disabled(job != nil)
        case .compare:
            Button("Export…") { save(package:true) }
                .help("Export comparison…").accessibilityLabel("Export comparison…")
                .disabled(job != nil || currentComparison == nil || failure != nil)
        case .export:
            Button("Export…") { save(package:true) }
                .disabled(job != nil || currentComparison == nil)
        case .door:
            Button("Export Door…") { save(package:true) }
                .disabled(job != nil || door == nil)
        }
    }

    @ViewBuilder private var moreItems: some View {
        if desk == .scene {
            statesItem
            Divider()
        }
        if desk == .compare {
            Toggle(isOn:$profileGPU) {
                Label("Profile GPU",systemImage:"speedometer")
            }.help("Time each decoder on the GPU at 1440p")
            Divider()
        }
        cameraItem
    }

    /// SwiftUI finds no shortcut in a toolbar menu that is closed, so these items are in the window too, out of sight.
    @ViewBuilder private var menuShortcuts: some View {
        if desk == .scene { statesItem }
        cameraItem
    }

    private var statesItem: some View {
        Button("Geometry states…",systemImage:"square.3.layers.3d") { editingStates = true }
            .keyboardShortcut("g",modifiers:[.command,.shift])
    }

    private var cameraItem: some View {
        Button("Reset Camera", systemImage:"viewfinder") { camera = Camera() }.keyboardShortcut("0")
    }

    private func problem(_ message: String) -> some View {
        HStack {
            Image(systemName:"exclamationmark.triangle.fill").foregroundStyle(.orange)
            VStack(alignment:.leading) {
                Text(message).lineLimit(2)
                Text("Check the scene and bake settings, then try again.").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Retry") { run(force:true) }
        }.padding(Theme.Spacing.content)
    }

    private func canvas(_ result: Comparison, split: Bool) -> some View {
        let comparing = desk == .compare && result.surfaces.count == methods.count
        let index = comparing ? (split ? left : singleMethod) : 1
        let id = result.surfaces.indices.contains(index) ? index : 0
        let other = split ? right : id
        let pair = comparing ? Viewport.Wipe(right: result.surfaces[other], revision: revision*10+other,
                                             fraction: split ? wipe : 1) : nil
        return Viewport(mesh: result.surfaces[id], revision: revision*10+id, camera: camera,
                        comparison: pair) { failure = $0 }
            .id(comparing)
            .allowsHitTesting(false)
    }
    private func sourceMenu(_ side: Binding<Int>) -> some View {
        Menu {
            ForEach(methods, id:\.self) { name in
                Button(LocalizedStringKey(name)) { side.wrappedValue = methods.firstIndex(of:name) ?? 0 }
            }
        } label: {
            Label(LocalizedStringKey(methods[side.wrappedValue]),systemImage:"chevron.down")
                .font(.caption.weight(.medium))
                .foregroundStyle(Theme.hudText).padding(.horizontal,9).padding(.vertical,5)
                .background(Theme.hudFill,in:Capsule())
        }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
    }

    private var stage: some View {
        GeometryReader { size in
            let width = size.size.width
            let split = desk == .compare && mode == 0
            ZStack {
                Theme.viewportBackground
                if let report {
                    canvas(report, split: split)
                    Color.clear.contentShape(Rectangle())
                        .gesture(DragGesture().onChanged { event in
                            let origin = dragStart ?? camera
                            dragStart = origin
                            camera.yaw = origin.yaw + event.translation.width*0.008
                            camera.pitch = min(1.55,max(-1.55,origin.pitch+event.translation.height*0.008))
                        }.onEnded { _ in dragStart = nil })
                        .onTapGesture(count:2) { camera = Camera() }
                        .accessibilityElement().accessibilityLabel("Irradiance preview")
                        .accessibilityValue(split ? "\(methods[left]) left, \(methods[right]) right, \(Int(wipe*100)) percent" : desk.rawValue)
                    if split && report.surfaces.count > 1 {
                        ZStack {
                            Rectangle().fill(.white.opacity(0.9)).frame(width:1.5)
                            Image(systemName:"arrow.left.and.right").font(.caption).foregroundStyle(.white)
                                .padding(7).background(Theme.hudFill,in:Circle())
                        }.frame(width:30).contentShape(Rectangle()).position(x:width*wipe,y:size.size.height/2)
                            .gesture(DragGesture(minimumDistance:0,coordinateSpace:.named("field")).onChanged { v in
                                wipe = min(1,max(0,v.location.x/max(1,width)))
                            })
                        VStack {
                            HStack { sourceMenu($left); Spacer(); sourceMenu($right) }
                            Spacer()
                        }.padding(12)
                    }
                } else if job != nil { ProgressView().controlSize(.large) }
                if hints {
                    VStack {
                        Spacer()
                        HStack {
                            StudioHUD(text: "\(report?.count ?? 0) " + String(localized:"samples"))
                            Spacer()
                            if desk == .compare, let report, profileGPU,
                               let cost = gpuLabel(report) { StudioHUD(text:cost) }
                        }
                    }.padding(10).allowsHitTesting(false)
                }
            }.coordinateSpace(name:"field")
        }
    }

    private func gpuLabel(_ report: Comparison) -> String? {
        func cost(_ method: Int) -> String? {
            guard report.results.indices.contains(method-1),
                  let gpu = report.results[method-1].gpu else { return nil }
            return String(format:"%.2f",gpu.nanosecondsPerPoint)
        }
        let ids = mode == 0 ? [left,right] : [singleMethod]
        guard ids.contains(where:{ cost($0) != nil }) else { return nil }
        return "GPU · "+ids.map { cost($0) ?? "—" }.joined(separator:" / ")+" "+String(localized:"ns/query")
    }

    private var results: some View {
        Table(report?.results ?? []) {
            TableColumn("Method") { Text(LocalizedStringKey($0.id)) }.width(min:100,ideal:128)
            TableColumn("Bytes") { Text("\($0.bytes)") }.width(min:50,ideal:68)
            TableColumn("Held-out") { Text(number($0.heldOut)) }.width(min:59,ideal:68)
            TableColumn("Leak set") { Text(number($0.leakSet)) }.width(min:55,ideal:68)
            TableColumn("Excess Y") { row in
                Text(number(row.meanExcessLuminance)).help("Mean excess luminance on blocked samples")
            }.width(min:60,ideal:72)
            TableColumn("CPU · ms") { Text(number($0.microseconds/1000)) }.width(min:65,ideal:78)
            if profileGPU {
                TableColumn("GPU · ms") { row in
                    Text(number(row.gpu?.medianGPUTimeMS)).help("Median GPU time for 2560 × 1440 queries")
                }.width(min:65,ideal:78)
            }
        }.font(.callout.monospacedDigit()).frame(height:133)
        .accessibilityLabel("Relative mean squared error and CPU time per sampled frame")
    }
    private func number(_ value: Double?) -> String { value.map { String(format:"%.4f",$0) } ?? "—" }

    private var chart: some View {
        VStack(alignment:.leading,spacing:5) {
            HStack {
                Text("Training loss").font(.headline)
                Spacer()
                Text(loss.last.map { String(format:"%.6f",$0) } ?? "—").monospacedDigit()
            }
            Canvas { context, size in
                guard let peak = loss.max(), peak > 0 else { return }
                var curve = Path()
                for i in loss.indices {
                    let p = CGPoint(x:size.width*Double(i)/Double(max(1,loss.count-1)),y:size.height*(1-Double(loss[i]/peak)))
                    if i==0 { curve.move(to:p) } else { curve.addLine(to:p) }
                }
                context.stroke(curve,with:.color(Theme.accent),lineWidth:2)
            }.frame(height:70).accessibilityLabel("Training loss by epoch")
        }.padding(12)
    }

    private struct Pose: Equatable {
        let weight: Double
        let latent: Bool
    }

    private func doorControls(_ bake: DoorBake) -> some View {
        let pose = Pose(weight:doorWeight,latent:latent)
        return VStack(alignment:.leading,spacing:8) {
            HStack {
                Slider(value:$doorWeight,in:0...1) { Text("Door opening") }
                Text("\(Int((doorWeight*90).rounded()))°").monospacedDigit().frame(minWidth:40)
                Toggle("Blend latents",isOn:$latent).toggleStyle(.checkbox)
            }
            HStack {
                Text("Patch / field")
                Text("\(bake.patchBytes) / \(bake.fieldBytes) B")
                Spacer()
                Text("Open relative MSE · patch / dedicated")
                Text("\(number(bake.openError)) / \(number(bake.dedicatedError))")
            }.font(.caption.monospacedDigit())
        }.padding(12).disabled(job != nil)
            .task(id:pose) {
                do {
                    let frame = try await Task.detached(priority:.userInitiated) {
                        try bake.preview(weight:pose.weight,latent:pose.latent)
                    }.value
                    try Task.checkCancellation()
                    guard desk == .door, door != nil else { return }
                    revision += 1
                    report = frame
                } catch is CancellationError {} catch { failure = error.localizedDescription }
            }
    }

    private var exportRow: some View {
        HStack {
            Label("Field, decoders and comparison report", systemImage:"shippingbox")
            Spacer()
            Button("Save Field…") { save(package:false) }.keyboardShortcut("e")
                .disabled(job != nil || currentComparison == nil)
        }.padding(12)
    }

    private var statusBar: some View {
        HStack(spacing:10) {
            if job != nil {
                if progress > 0 { ProgressView(value:progress).frame(width:70) }
                else { ProgressView().controlSize(.small) }
                Button("Cancel",action:cancel).keyboardShortcut(".")
            } else if report == nil && failure == nil && door == nil {
                Button("Retry") { run() }
            }
            Text(status).font(.caption).lineLimit(1)
            if let output { Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([output]) } }
            Spacer()
            if desk == .compare && mode == 0 {
                Slider(value:$wipe,in:0...1) { Text("Wipe") }.frame(width:120)
            }
            Slider(value:$camera.zoom,in:0.35...3) { Text("Zoom") }.frame(width:120)
        }.padding(.horizontal,12).frame(height:42).controlSize(.small)
    }

    private func stopJob() {
        runID = UUID()
        training.ended()
        job?.cancel()
        job = nil
    }

    private func cancel() {
        stopJob()
        // An interrupted update must not make the previous scene exportable.
        // Cancelling just the file write can keep its current comparison.
        if desk != .door && currentComparison == nil { report = nil }
        status = String(localized:"Cancelled")
    }

    private func run(force: Bool = false) {
        stopJob()
        let id = runID
        let target = desk, project = document.project, show = markers
        door = nil
        if target == .door || report?.surfaces.count == 1 { report = nil }
        let measure = profileGPU && target == .compare
        let useCPU = cpuReference && (target == .sample || target == .compare)
        failure = nil
        output = nil
        progress = 0
        if force || target == .sample || target == .scene { loss = [] }
        status = measure ? String(localized:"Profiling decoders…") : String(localized:"Preparing scene…")
        let began: @Sendable () -> Void = {
            Task { @MainActor in
                guard id == runID, job != nil else { return }
                training.began(in:document,byPerson:force) { cancel() }
            }
        }
        job = Task {
            defer { if id == runID { training.ended() } }
            do {
                try await Task.sleep(for:.milliseconds(120))
                if target == .door {
                    guard project.input == nil else {
                        failure = String(localized:"Choose Use Sample to bake the hinged door.")
                        status = String(localized:"Door")
                        job = nil
                        return
                    }
                    status = String(localized:"Fitting door patch…")
                    let fit = Task.detached(priority:.userInitiated) { try DoorBake.baked(project,retrain:force,began:began) }
                    let baked = try await withTaskCancellationHandler { try await fit.value } onCancel: { fit.cancel() }
                    guard id == runID else { return }
                    door = baked
                    status = String(localized:"Door · CPU reference")
                    job = nil
                    return
                }
                let work = Task.detached(priority:.userInitiated) {
                    if target == .scene || target == .sample {
                        return try Engine.scenePreview(project,coverage:target == .sample,cpuReference:useCPU)
                    }
                    return try Engine.comparison(project,retrain:force,mark:show && target == .compare,cpuReference:useCPU,profileGPU:measure,progress:{ epoch, value in
                        Task { @MainActor in
                            guard id == runID else { return }
                            if epoch == 1 { loss = [] }
                            loss.append(value)
                            progress = Double(epoch)/project["epochs"]
                            status = String(localized:"Epoch") + " \(epoch) / \(Int(project["epochs"]))"
                        }
                    },began:began)
                }
                let result = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                guard id == runID else { return }
                revision += 1
                report = result
                status = "\(result.sceneTriangles) " + String(localized:"triangles")
                if target == .compare {
                    status += " · \(result.wallSamples.count)/\(result.heldOutCount) " + String(localized:"held-out samples with blocked paths")
                }
                if useCPU { status += " · " + String(localized:"CPU reference") }
            } catch {
                guard id == runID else { return }
                report = nil
                failure = error.localizedDescription
                status = String(localized:"Bake failed")
            }
            job = nil
        }
    }

    private func load(_ url: URL) async {
        do {
            let next = try await Task.detached {
                let scope = url.startAccessingSecurityScopedResource()
                defer { if scope { url.stopAccessingSecurityScopedResource() } }
                var next = Project()
                next.input = try Data(contentsOf:url)
                next.inputName = url.lastPathComponent
                next.name = url.deletingPathExtension().lastPathComponent
                _ = try Engine.scenePreview(next,coverage:false)
                return next
            }.value
            document.change(next,undo:undo,name:"Import")
        } catch { failure = error.localizedDescription }
    }

    private func save(package: Bool) {
        guard job == nil else { return }
        let source = document.project, snapshot = currentComparison, compare = desk == .compare
        let selection = runID
        let panel = NSSavePanel()
        let state = desk == .door ? door : nil
        guard state != nil || snapshot != nil else { return }
        panel.nameFieldStringValue = source.name+(state != nil ? " Door" : (package ? " Bake":".nlight"))
        guard panel.runModal() == .OK, let url = panel.url,
              selection == runID, source == document.project else { return }
        let id = UUID()
        runID = id
        status = String(localized:"Exporting…")
        // The states are trained for this export.
        if state == nil, package, !compare, source.stateGroups != nil { training.began(in:document,byPerson:true) { cancel() } }
        job = Task {
            defer { if id == runID { training.ended() } }
            do {
                let work = Task.detached {
                    if let state {
                        try state.export(to:url)
                        Engine.markDoorExported(source)
                    } else if package, !compare, source.stateGroups != nil {
                        try GeometryBake(source).export(to:url)
                    } else if package {
                        guard let snapshot else { throw StudioError("Run Compare before exporting.") }
                        try snapshot.exportComparison(to:url)
                        Engine.markExported(source)
                    } else {
                        try Task.checkCancellation()
                        try Engine.export(source,to:url)
                        // Geometry states are baked for each export, and the field in memory isn't one of them.
                        if source.stateGroups == nil { Engine.markExported(source) }
                    }
                }
                try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                guard id == runID else { return }
                output = url
                status = String(localized:"Export complete")
            } catch {
                guard id == runID else { return }
                failure = error.localizedDescription
                status = String(localized:"Export failed")
            }
            job = nil
        }
    }
}
