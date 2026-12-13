import SwiftUI
import UniformTypeIdentifiers
import StudioKit

@Observable final class StudioDocument: Document {
    static let readableContentTypes = [UTType(exportedAs: Studio.identifier + ".project", conformingTo: .json)]
    var project = Project()

    func reader(configuration: sending ReadConfiguration) -> sending FileWrapperDocumentReader<Project> {
        FileWrapperDocumentReader(configuration) { wrapper in
            guard let data = wrapper.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
            return try Project.read(data)
        }
    }
    func writer(configuration: sending WriteConfiguration) -> sending FileWrapperDocumentWriter<Project> {
        FileWrapperDocumentWriter(configuration) { project, _ in
            FileWrapper(regularFileWithContents: try project.encoded())
        }
    }
    @MainActor func snapshot(contentType: UTType) async throws -> sending Project { project }
    @MainActor func apply(snapshot: sending Project, previous: sending Project?) async throws {
        project = snapshot
        #if DEBUG
        Renderer.verifySample(snapshot)
        #endif
    }

    @MainActor func change(_ next: Project, undo: UndoManager?, name: String) {
        let previous = project
        guard previous != next else { return }
        undo?.registerUndo(withTarget: self) { [weak undo] doc in
            doc.change(previous, undo: undo, name: name)
        }
        undo?.setActionName(name)
        project = next
    }
}

@main struct StudioApp: App {
    var body: some Scene {
        DocumentGroup { (document: StudioDocument) in
            Editor(document: document)
                .frame(minWidth: 940, minHeight: 600)
        } makeDocument: { _, _ in StudioDocument() }
        .defaultSize(width: 1000, height: 640)
        .commands { InspectorCommands(); StudioCommands() }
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
