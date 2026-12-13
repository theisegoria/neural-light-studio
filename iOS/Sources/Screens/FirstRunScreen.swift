import SwiftUI

struct CapabilityList: View {
    let capabilities: Capabilities
    let isReplay: Bool

    private func row(_ name: String, _ value: Bool) -> some View {
        LabeledContent(name, value: value ? "yes" : "no")
            .accessibilityIdentifier("capability-" + name)
    }

    var body: some View {
        row("Camera", capabilities.camera)
        row("RAW brackets", capabilities.raw)
        row("LiDAR", capabilities.lidar)
        row("World tracking", capabilities.worldTracking)
        row("Motion sensors", capabilities.motion)
        LabeledContent("Brackets per shot", value: "\(capabilities.maxBrackets)")
        if isReplay {
            Text("This is the replay source. It plays a recorded synthetic capture and uses no sensor.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }
}

struct FirstRunScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        NavigationStack {
            Form {
                Section("What it records") {
                    Text("Light Reference photographs a room under known lamps as exposure brackets and merges them into one linear image. It also records where the camera was and, on a LiDAR iPhone, a mesh of the room with the lamps you place.")
                }
                Section("Where it goes") {
                    Text("Captures stay in this app's Documents folder on this iPhone, protected while the phone is locked. Nothing is sent anywhere until you share a capture or send it to a Mac you paired.")
                }
                Section("Privacy") {
                    Text("Photos and a room scan show your home. The app records no location, runs no analytics and makes no network connection except the local link to a Mac you paired.")
                }
                Section("This iPhone") {
                    CapabilityList(capabilities: model.source.capabilities, isReplay: model.source.isReplay)
                }
                Section {
                    Button("Continue") { model.firstRunDone = true }
                        .accessibilityIdentifier("continue")
                }
            }
            .navigationTitle("Light Reference")
        }
    }
}
