import SwiftUI

struct ShootScreen: View {
    @Environment(AppModel.self) private var model
    @State private var showClipped = true
    @State private var newLamp = ""

    var body: some View {
        @Bindable var model = model
        let preview = model.source.preview
        NavigationStack {
            Form {
                Section {
                    PreviewPane(showOverlay: showClipped)
                    Toggle("Show clipped pixels", isOn: $showClipped)
                    LabeledContent("Clipped", value: String(format: "%.1f%%", preview.clippedFraction * 100))
                        .accessibilityIdentifier("clipped-fraction")
                }
                Section("Lamps lit for this shot") {
                    ForEach($model.lamps) { $lamp in
                        Toggle(lamp.name, isOn: $lamp.isOn)
                            .accessibilityIdentifier("lamp-" + lamp.name)
                    }
                    .onDelete { model.lamps.remove(atOffsets: $0) }
                    HStack {
                        TextField("New lamp name", text: $newLamp)
                            .accessibilityIdentifier("new-lamp")
                        Button("Add") { model.addLamp(named: newLamp); newLamp = "" }
                            .disabled(newLamp.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                .disabled(model.busy)
                Section {
                    Button {
                        Task { await model.shoot() }
                    } label: {
                        Label(model.busy ? "Working…" : "Shoot \(model.plan.count) brackets", systemImage: "camera.aperture")
                    }
                    .disabled(model.busy)
                    .accessibilityIdentifier("shoot")
                    if !preview.steady { Label("The phone is moving.", systemImage: "hand.raised").font(.footnote) }
                    MessageLine()
                }
                Section("This capture") {
                    if model.draft.shots.isEmpty { Text("No shots yet.").foregroundStyle(.secondary) }
                    else {
                        ProgressView(value: Double(model.shotBytes), total: Double(model.captureByteLimit)) {
                            LabeledContent("Shot files", value: ByteCountFormatter.string(fromByteCount: Int64(model.shotBytes), countStyle: .binary))
                        }
                        .accessibilityIdentifier("draft-shot-size")
                        Text("The 1 GiB capture limit also includes the room and lights.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    ForEach(model.draft.shots) { shot in
                        LabeledContent("Shot \(shot.id)", value: shot.lampsOn.isEmpty ? "no lamps" : shot.lampsOn.joined(separator: ", "))
                            .accessibilityIdentifier("shot-" + shot.id)
                    }
                    TextField("Notes", text: $model.notes, axis: .vertical)
                    Button("Save Capture") { model.saveCapture() }
                        .disabled(model.draft.shots.isEmpty || model.busy)
                        .accessibilityIdentifier("save-capture")
                    Button("Discard", role: .destructive) { model.discardDraft() }
                        .disabled(model.busy || (model.draft.shots.isEmpty && model.draft.room.isEmpty))
                }
            }
            .navigationTitle("Shoot")
        }
    }
}
