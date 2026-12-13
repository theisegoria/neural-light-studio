import SwiftUI
import StudioKit
import UniformTypeIdentifiers

/// One gain slider with its layer name. Renaming is an undoable project edit.
struct LayerRow: View {
    let document: StudioDocument
    let index: Int
    @Environment(\.undoManager) private var undo
    @State private var renaming = false
    @State private var draft = ""
    @State private var issue: String?

    private func rename(_ name: String) {
        do {
            var next = document.project
            try next.renameLayer(index,to:name)
            document.change(next,undo:undo,name:String(localized:"Rename Light Layer"))
            issue = nil
        } catch {
            issue = error.localizedDescription
        }
    }

    var body: some View {
        let project = document.project
        let warm = index.isMultiple(of:2)
        let assigned = project.assignedLayerName(index)
        VStack(alignment:.leading,spacing:4) {
            HStack {
                Circle().fill(warm ? Theme.accent : Color.cyan).frame(width:9,height:9)
                ParameterRow(control:Control(Project.layerID(index),assigned ?? "Lamp \(index+1)",0...3,
                                             project[warm ? "warm":"cool"],0.05),
                             document:document,verbatim:assigned != nil)
                Button("Rename Layer…",systemImage:"pencil") {
                    draft = project.layerNames?[Project.layerID(index)] ?? ""
                    renaming = true
                }.labelStyle(.iconOnly).buttonStyle(.borderless).help("Rename this light layer")
            }
            if let issue {
                Label(issue,systemImage:"exclamationmark.triangle").font(.caption)
                    .fixedSize(horizontal:false,vertical:true)
            }
        }
        .alert("Rename Light Layer",isPresented:$renaming) {
            TextField("Layer name",text:$draft)
            Button("Rename") { rename(draft) }
            Button("Use Default Name") { rename("") }
            Button("Cancel",role:.cancel) {}
        } message: {
            Text("The name is saved in this project and written beside exported fields. The layer keeps its ID for curves.")
        }
    }
}

/// Import explicit lights, split layers that hold several of them and merge layers.
struct LightRigControls: View {
    let document: StudioDocument
    @Environment(\.undoManager) private var undo
    @State private var importing = false
    @State private var note: String?
    @State private var issue: String?

    private func apply(_ name: String,_ edit: (inout Project) throws -> Void) {
        do {
            var next = document.project
            try edit(&next)
            document.change(next,undo:undo,name:name)
            issue = nil
        } catch {
            issue = error.localizedDescription
        }
    }

    private func load(_ url: URL) async {
        let base = document.project
        do {
            let (next,skipped) = try await Task.detached {
                let scope = url.startAccessingSecurityScopedResource()
                defer { if scope { url.stopAccessingSecurityScopedResource() } }
                let found = try Project.sceneLights(gltf:Data(contentsOf:url,options:.mappedIfSafe))
                var next = base
                try next.setLights(found.lights)
                return (next,found.skipped)
            }.value
            guard document.project == base else {
                issue = String(localized:"The project changed during the import. Import the lights again.")
                return
            }
            document.change(next,undo:undo,name:String(localized:"Import Lights"))
            note = skipped.isEmpty ? nil : String(localized:"Left out: \(skipped.joined(separator:", "))")
            issue = nil
        } catch {
            issue = error.localizedDescription
        }
    }

    var body: some View {
        let project = document.project
        let count = Int(project["layers"])
        VStack(alignment:.leading,spacing:8) {
            Text("Lights").textCase(.uppercase).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            if let lights = project.lights {
                LabeledContent("Explicit lights",value:String(lights.count))
                LabeledContent("Light layers",value:String(count))
                ForEach(0..<count,id:\.self) { layer in
                    let members = project.lightIndices(inLayer:layer)
                    if members.count > 1 {
                        Menu {
                            ForEach(members,id:\.self) { member in
                                Button { apply(String(localized:"Split Light Layer")) { try $0.splitLayer(layer,moving:[member]) } }
                                label: { Text(verbatim:lights[member].name) }
                            }
                        } label: {
                            Text("Split \(project.layerTitle(layer)) · \(members.count) lights")
                        }.disabled(count >= 32)
                    }
                }
                Text("Splitting moves the chosen light to a new last layer at the same gain. Existing layer IDs stay. Train again to bake the new layer.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                if count > 1 {
                    ForEach(0..<count,id:\.self) { layer in
                        Menu {
                            ForEach(0..<count,id:\.self) { other in
                                if other != layer {
                                    Button { apply(String(localized:"Merge Light Layers")) { try $0.mergeLayer(layer,into:other) } }
                                    label: { Text(verbatim:project.layerTitle(other)) }
                                }
                            }
                        } label: {
                            Text("Merge \(project.layerTitle(layer)) into…")
                        }
                    }
                    Text("Merging moves a layer's lights into another layer and removes it. Later layers move down one ID. The mix stays the same: with different gains the merged layer takes the larger gain and the quieter lights are dimmed to match. Train again to bake the result.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                }
                Button("Use Built-in Lamps") { apply(String(localized:"Remove Explicit Lights")) { $0.removeLights() } }
            } else {
                Text("The built-in ring places one lamp per layer.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
            Button("Import Lights…",systemImage:"lightbulb") { importing = true }
                .help("Read KHR_lights_punctual point, spot and directional lights from an embedded glTF file")
            if let note {
                Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
            if let issue {
                Label(issue,systemImage:"exclamationmark.triangle").font(.caption)
                    .fixedSize(horizontal:false,vertical:true)
            }
        }
        .fileImporter(isPresented:$importing,allowedContentTypes:[UTType(filenameExtension:"gltf") ?? .data]) { result in
            switch result {
            case .success(let url): Task { await load(url) }
            case .failure(let error): issue = error.localizedDescription
            }
        }
    }
}
