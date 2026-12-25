import CompanionFormat
import StudioKit
import SwiftUI
import UniformTypeIdentifiers

extension Notification.Name {
    static let studioImportCapture = Notification.Name(Studio.identifier + ".importCapture")
}

extension UTType {
    /// A capture folder from the Light Reference iPhone app.
    static let lightReferenceCapture = UTType(importedAs: CaptureBundle.format)
}

/// File > Import Capture…
struct CaptureCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .importExport) {
            Button("Import Capture…") { NotificationCenter.default.post(name: .studioImportCapture, object: nil) }
                .keyboardShortcut("i", modifiers: [.shift, .command])
            Button("Import Received Capture…") {
                NotificationCenter.default.post(name: .studioImportCapture, object: PhoneInbox.inbox)
            }
            Button("Pair iPhone…") { openWindow(id: "pair-iphone") }
        }
    }
}

extension View {
    func captureImport(_ document: StudioDocument) -> some View { modifier(CaptureImportModifier(document: document)) }
}

/// Checks a capture, copies it to `captures/` beside the project and pins it as a
/// reference of kind `capture`, the same record `neural-light import-capture` writes.
private struct CaptureImportModifier: ViewModifier {
    @Bindable var document: StudioDocument
    @Environment(\.controlActiveState) private var activeState
    @State private var choosing = false
    @State private var folder: URL?
    @State private var imported: String?

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .studioImportCapture)) { notification in
                // Every open project hears the menu item. Only the front one acts.
                guard activeState == .key else { return }
                if document.configuration?.fileURL == nil {
                    document.historyIssue = String(localized: "Save the project before importing a capture.")
                } else if document.history?.enrolled != true {
                    document.historyIssue = String(localized: "Enable project history before importing a capture.")
                } else {
                    folder = notification.object as? URL
                    document.historyIssue = nil
                    choosing = true
                }
            }
            .fileImporter(isPresented: $choosing, allowedContentTypes: [.lightReferenceCapture, .folder]) { result in
                switch result {
                case .success(let url): add(url)
                case .failure(let error):
                    if (error as NSError).code != NSUserCancelledError { document.historyIssue = error.localizedDescription }
                }
            }
            .fileDialogDefaultDirectory(folder)
            .alert("Capture Imported", isPresented: Binding(get: { imported != nil }, set: { if !$0 { imported = nil } })) {
                Button("OK") { imported = nil }
            } message: { Text(verbatim: imported ?? "") }
    }

    private func add(_ bundle: URL) {
        guard let project = document.configuration?.fileURL, let history = document.history, history.enrolled else { return }
        let id = history.projectId, roles = Set(history.references.map(\.role))
        Task {
            do {
                let result = try await Self.prepare(bundle, project: project, roles: roles)
                guard project == document.configuration?.fileURL, id == document.history?.projectId,
                      document.history?.enrolled == true,
                      document.history?.references.contains(where: { $0.role == result.reference.role }) == false else {
                    throw StudioError(String(localized: "The project changed during the import. Try again."))
                }
                document.addReference(result.reference)
                if document.history?.references.contains(result.reference) == true {
                    imported = String(localized: "\(result.shots) shots copied to \(result.reference.path). Open Compare → Compare Reference Photo to measure a shot.")
                }
            } catch { document.historyIssue = error.localizedDescription }
        }
    }

    @concurrent private static func prepare(_ bundle: URL, project: URL, roles: Set<String>) async throws
        -> (reference: HistoryReference, shots: Int) {
        let scoped = bundle.startAccessingSecurityScopedResource()
        defer { if scoped { bundle.stopAccessingSecurityScopedResource() } }
        let checked: CaptureBundle
        do { checked = try CaptureBundle(url: bundle) } catch let error as CaptureError { throw StudioError(error.message) }
        let role = CaptureImport.defaultRole(checked.manifest)
        guard !roles.contains(role) else { throw StudioError(String(localized: "This capture is already in the project.")) }
        let copied = try CaptureImport.copy(checked: checked, besideProject: project)
        do {
            let reference = try HistoryReference.make(file: copied.url, relativeTo: project, kind: "capture", role: role)
            return (reference, LightReferenceInfo.shots(copied.manifest).count)
        } catch {
            try? FileManager.default.removeItem(at: copied.url)
            throw error
        }
    }
}
