import SwiftUI
import StudioKit

struct Controls: View {
    let document: StudioDocument
    let workspace: String
    let extent: Float?
    @Binding var baseline: Int
    @Binding var markers: Bool
    @Binding var cpuReference: Bool
    @State private var comparingPhoto = false
    @Environment(\.undoManager) private var undo

    private var project: Project { document.project }
    private var cell: String {
        guard let extent else { return "—" }
        return String(format: "%.1f cm", Double(extent)*100 / exp2(project["level"]))
    }

    private func heading(_ key: LocalizedStringKey) -> some View {
        Text(key).textCase(.uppercase).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
    }

    private func row(_ name: String) -> some View {
        Group {
            if let control = Engine.controls.first(where: { $0.key == name }) {
                ParameterRow(control:control,document:document)
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:14) {
                if workspace == "Sample" || workspace == "Compare" {
                    heading("Reference tracer")
                    Picker("Reference tracer", selection: $cpuReference) {
                        Text("Metal").tag(false)
                        Text("CPU").tag(true)
                    }.pickerStyle(.segmented).labelsHidden()
                    if cpuReference {
                        Text("CPU traces the reference. Training and field export still use Metal samples.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                    }
                    Divider()
                }
                if workspace == "Scene" {
                    heading("Scene")
                    if project.input == nil { row("height") }
                    else { Text(project.inputName ?? "glTF").lineLimit(2) }
                    LabeledContent("Bounds",value:extent.map { String(format:"%.2f m",$0) } ?? "—")
                    if let groups = project.stateGroups {
                        LabeledContent("Geometry states",value:String(groups.count))
                        Text("Scene shows the base pose. Open Geometry states to blend or export variants.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                    }
                    Divider()
                    LightRigControls(document:document)
                    Divider()
                }
                if workspace == "Door" {
                    heading("Door")
                    Text("The sample room has one hinged door. CPU traces train both endpoints. The frame and leaf are unlit guides.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                    Text("Blend latents uses a single decode with requantized grids. Export includes both methods.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                    Divider()
                }
                if workspace == "Train" || workspace == "Sample" || workspace == "Door" {
                    heading("Sampling")
                    row("rays")
                    if workspace == "Train" || workspace == "Door" { row("epochs") }
                    Divider()
                }
                if workspace != "Sample" && workspace != "Export" {
                    heading("Light layers")
                    if workspace != "Compare" {
                        if project.lights == nil { row("layers") }
                        else {
                            Text("Explicit lights set the layer count. Split a layer in Scene.")
                                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                        }
                    }
                    ForEach(0..<Int(project["layers"]),id:\.self) { index in
                        LayerRow(document:document,index:index)
                    }
                    if workspace != "Door" { Text("Adjust intensities without rebaking.").font(.caption).italic().foregroundStyle(.secondary) }
                    if workspace == "Compare" {
                        row("exposure")
                        Divider()
                        CurveControls(document: document)
                    }
                    Divider()
                }
                heading("Grid")
                LabeledContent(project.stateGroups == nil ? "File size" : "Base field",value:"\(Engine.byteCount(project)) B").monospacedDigit()
                LabeledContent("Finest cell",value:cell)
                LabeledContent("Levels",value:"R, R/2, R/4")
                if workspace != "Export" { row("level") }
                if workspace == "Compare" {
                    Divider()
                    Button("Compare Reference Photo…", systemImage: "camera.aperture") { comparingPhoto = true }
                        .sheet(isPresented: $comparingPhoto) { PhotoComparisonSheet(document: document) }
                    heading("Baseline")
                    Picker("Baseline",selection:$baseline) {
                        Text("SH 1").tag(4)
                        Text("SH 2").tag(2)
                        Text("SH 2 + vis.").tag(3)
                        if ![2,3,4].contains(baseline) {Text("Other").tag(baseline)}
                    }.pickerStyle(.segmented).labelsHidden()
                    Toggle("Show leak set",isOn:$markers).toggleStyle(.switch).controlSize(.small)
                    Text("Orange marks held-out samples where a wall blocks part of the probe interpolation.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                    Text("All methods use the same file size. GPU timings repeat the held-out points at 1440p without drawing the scene.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                }
                if workspace == "Export" {
                    Divider()
                    heading("Export")
                    Text("Save all light layers for runtime mixing. Display exposure and the preview mix stay in this project.").font(.callout)
                }
                Divider()
                Button("Reset Controls") {
                    document.change(project.resettingControls(),undo:undo,name:"Reset Controls")
                }
                if project.input != nil {
                    Button("Use Sample") { document.change(Project(),undo:undo,name:"Use Sample") }
                }
            }.padding(Theme.Spacing.inspector)
        }
    }
}

struct ParameterRow: View {
    let control: Control
    let document: StudioDocument
    /// Author-supplied titles are shown as typed, without localization or Markdown.
    var verbatim = false
    @Environment(\.undoManager) private var undo
    @State private var draft: Double?
    private var value: Double { draft ?? document.project.values[control.key] ?? control.initial }
    private func update(_ newValue: Double) {
        var next = document.project
        next[control.key] = newValue
        document.change(next, undo: undo, name: control.title)
    }
    var body: some View {
        if control.step == 1 && control.range == 0...1 {
            Toggle(control.title, isOn: Binding(get: { value > 0.5 }, set: { update($0 ? 1 : 0) }))
        } else {
            VStack(spacing: 5) {
                HStack {
                    (verbatim ? Text(verbatim:control.title) : Text(LocalizedStringKey(control.title)))
                        .font(.callout).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(value, format: .number.precision(.fractionLength(0...3))).monospacedDigit().foregroundStyle(.secondary)
                }
                Slider(value: Binding(get: { value }, set: { newValue in
                    // Quantize the value without asking SwiftUI to lay out thousands of tick labels.
                    let start = control.range.lowerBound
                    let ticks = ((newValue - start) / control.step).rounded()
                    let next = min(control.range.upperBound, max(start, start + ticks * control.step))
                    if draft == nil { update(next) } else { draft = next }
                }), in: control.range) {
                    Text(LocalizedStringKey(control.title))
                } onEditingChanged: { editing in
                    if editing { draft = value }
                    else if let current = draft { draft = nil; update(current) }
                }.labelsHidden().controlSize(.small)
            }
        }
    }
}
