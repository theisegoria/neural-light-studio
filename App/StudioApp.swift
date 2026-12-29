import SwiftUI
import UniformTypeIdentifiers
import StudioKit

@main struct StudioApp: App {
    @NSApplicationDelegateAdaptor(TrainingDelegate.self) private var training
    var body: some Scene {
        DocumentGroup { (document: StudioDocument) in
            Editor(document: document)
                .studioHistory(document)
                .captureImport(document)
                .asksBeforeClosing(document)
                .frame(minWidth: 940, minHeight: 600)
        } makeDocument: { configuration, _ in StudioDocument(configuration: configuration) }
        .defaultSize(width: 1000, height: 640)
        .commands { InspectorCommands(); StudioCommands(); CaptureCommands() }
        Window("Pair iPhone", id: "pair-iphone") { PairPhoneWindow() }
            .windowResizability(.contentSize)
            .restorationBehavior(.disabled)
        Settings {
            Form {
                Toggle("Show viewport metrics", isOn: $showMetrics)
                Toggle("Show interaction hints", isOn: $hints)
            }.padding(24).frame(width: 330)
        }
    }
    @AppStorage("metrics") private var showMetrics = true
    @AppStorage("hints") private var hints = true
}

extension Color {
    static let studio = Color(red: Double(Studio.accent >> 16) / 255, green: Double(Studio.accent >> 8 & 255) / 255, blue: Double(Studio.accent & 255) / 255)
}
