import SwiftUI
import UniformTypeIdentifiers
import StudioKit

/// The document has an archive. Exporters and Studio Link only see the project.
struct StudioDocumentSnapshot: Sendable {
    let project: Project
    let history: HistoryTimeline

    init(data: Data) throws {
        do { history = try HistoryTimeline(data:data,tool:Studio.cli) }
        catch let issue as HistoryError {
            throw HistoryError(verbatim:NSLocalizedString(issue.message,comment:"Opening a project history archive"))
        }
        project = try Project.read(history.current)
    }

    init(project: Project,history: HistoryTimeline) {
        self.project = project
        self.history = history
    }

    func encoded() throws -> Data { try history.encoded() }
}

struct StudioDocumentWriter: DocumentWriter {
    let writer: FileWrapperDocumentWriter<StudioDocumentSnapshot>
    let session: GameLinkSession

    init(configuration: sending DocumentWriteConfiguration,session: GameLinkSession) {
        self.session = session
        writer = FileWrapperDocumentWriter(configuration) { snapshot,_ in
            FileWrapper(regularFileWithContents:try snapshot.encoded())
        }
    }

    @concurrent func write(snapshot: sending StudioDocumentSnapshot,to destination: sending URL,
                           previous: sending StudioDocumentSnapshot?,progress: consuming Subprogress) async throws {
        try await writer.write(snapshot:snapshot,to:destination,previous:previous,progress:progress)
        await session.saved(snapshot.project)
    }
}

@Observable final class StudioDocument: Document {
    static let readableContentTypes = [UTType(exportedAs: Studio.identifier + ".project",conformingTo:.json)]
    private(set) var project = Project()
    let gameLink = GameLinkSession()
    private(set) var history: HistoryTimeline?
    let configuration: URLDocumentConfiguration?
    var historyIssue: String?
    var offerHistory = false
    var referenceStatus = [String:String]()
    var referenceRefresh = 0
    private(set) var restoreGeneration = 0
    @ObservationIgnored private var explained = false
    @ObservationIgnored private weak var manager: UndoManager?
    @ObservationIgnored private weak var owner: NSDocument?
    @ObservationIgnored private var restoring = false
    private(set) var historyRestorePending = false
    // Copies of the same archive share a project UUID but never an undo scope.
    private let undoScope = UUID().uuidString
    private static let scopeKey = UndoManager.UserInfoKey(rawValue:"studio.project.undoScope")
    private static var blockedMessage: String {
        String(localized:"Finish the current edit before restoring history.")
    }

    init(configuration: URLDocumentConfiguration? = nil) {
        self.configuration = configuration
        history = try? HistoryTimeline(data:project.encoded(),tool:Studio.cli)
    }

    /// A new document that starts from a project's contents, with its history.
    init(example snapshot: StudioDocumentSnapshot) {
        configuration = nil
        project = snapshot.project
        history = snapshot.history
        explained = snapshot.history.enrolled
    }

    func reader(configuration: sending ReadConfiguration) -> sending FileWrapperDocumentReader<StudioDocumentSnapshot> {
        FileWrapperDocumentReader(configuration) { wrapper in
            guard let data = wrapper.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
            return try StudioDocumentSnapshot(data:data)
        }
    }

    func writer(configuration: sending WriteConfiguration) -> sending StudioDocumentWriter {
        StudioDocumentWriter(configuration:configuration,session:gameLink)
    }

    @MainActor func snapshot(contentType: UTType) async throws -> sending StudioDocumentSnapshot {
        let timeline = try history ?? HistoryTimeline(data:project.encoded(),tool:Studio.cli)
        return StudioDocumentSnapshot(project:project,history:timeline)
    }

    @MainActor func apply(snapshot: sending StudioDocumentSnapshot,previous: sending StudioDocumentSnapshot?) async throws {
        manager?.removeAllActions(withTarget:self)
        manager = nil
        owner = nil
        historyRestorePending = false
        project = snapshot.project
        history = snapshot.history
        referenceStatus = [:]
        historyIssue = nil
        offerHistory = false
        explained = snapshot.history.enrolled
        restoreGeneration += 1
        // Does nothing unless a test or release script asked for a launch check.
        Renderer.verifySample(snapshot.project)
    }

    @MainActor private func ready(_ undo: UndoManager) -> Bool {
        undo.isUndoRegistrationEnabled && undo.groupingLevel == 0 && !undo.isUndoing && !undo.isRedoing
    }

    @MainActor func attachHistory(_ undo: UndoManager?, document: NSDocument? = nil) {
        guard let undo, !restoring else { return }
        if manager !== undo {
            manager?.removeAllActions(withTarget:self)
            manager = undo
            owner = document ?? NSDocumentController.shared.documents.first { $0.undoManager === undo }
            historyRestorePending = history?.steps.isEmpty == false
        } else if let document {
            owner = document
        }
        retryHistory(undo)
    }

    /// A field editor can temporarily own redo or have an open group. Keep the
    /// restoration pending until the same manager can accept the saved stack.
    @MainActor func retryHistory(_ undo: UndoManager?) {
        guard historyRestorePending, !restoring, let undo, manager === undo, let history,
              ready(undo), undo.redoCount == 0 else { return }
        historyRestorePending = false
        seed(undo,from:history)
        if historyIssue == Self.blockedMessage { historyIssue = nil }
    }

    /// Seeding must not schedule a save on open. Temporarily separate
    /// NSDocument's observer, then reconnect the exact same manager.
    @MainActor private func seed(_ undo: UndoManager,from timeline: HistoryTimeline) {
        let host = owner?.undoManager === undo ? owner:nil
        let automatic = undo.groupsByEvent, limit = undo.levelsOfUndo
        restoring = true
        host?.undoManager = UndoManager()
        undo.groupsByEvent = false
        // All redo registrations must survive until we reach the saved head.
        // Reapply the native undo limit only after splitting the two stacks.
        if limit != 0 { undo.levelsOfUndo = 0 }
        defer {
            if limit != 0 { undo.levelsOfUndo = limit }
            undo.groupsByEvent = automatic
            host?.undoManager = undo
            restoring = false
        }
        undo.removeAllActions(withTarget:self)
        for step in timeline.steps { register(undo,name:step.op,backwards:true) }
        for _ in timeline.cursor..<timeline.steps.count { undo.undo() }
    }

    @MainActor private func ownsNextAction(_ undo: UndoManager,backwards: Bool) -> Bool {
        let scope = backwards ? undo.undoActionUserInfoValue(forKey:Self.scopeKey)
                              : undo.redoActionUserInfoValue(forKey:Self.scopeKey)
        return (scope as? String) == undoScope
    }

    /// The system Edit menu keeps its normal responder-chain behavior. A
    /// project-history button must never consume a different editor's action.
    @MainActor func performHistoryMove(_ undo: UndoManager?,backwards: Bool) {
        retryHistory(undo)
        guard let undo, manager === undo, !historyRestorePending, ready(undo),
              ownsNextAction(undo,backwards:backwards) else {
            historyIssue = Self.blockedMessage
            return
        }
        if backwards { undo.undo() } else { undo.redo() }
    }

    static func historyAction(_ name: String) -> String {
        NSLocalizedString(name,comment:"Project history action")
    }

    @MainActor private func register(_ undo: UndoManager,name: String,backwards: Bool) {
        let ownGroup = !undo.isUndoing && !undo.isRedoing && undo.groupingLevel == 0
        let automatic = undo.groupsByEvent
        if ownGroup {
            undo.groupsByEvent = false
            undo.beginUndoGrouping()
        }
        undo.registerUndo(withTarget:self) { [weak undo] doc in
            guard let undo else { return }
            do {
                if !doc.restoring { try doc.move(backwards:backwards) }
                doc.register(undo,name:name,backwards:!backwards)
            } catch { doc.historyIssue = error.localizedDescription }
        }
        undo.setActionName(Self.historyAction(name))
        undo.setActionUserInfoValue(undoScope,forKey:Self.scopeKey)
        if ownGroup {
            undo.endUndoGrouping()
            undo.groupsByEvent = automatic
        }
    }

    @MainActor private func move(backwards: Bool) throws {
        guard var updated = history else { throw CocoaError(.fileReadCorruptFile) }
        if backwards { try updated.undo() } else { try updated.redo() }
        let restored = try Project.read(updated.current)
        project = restored
        history = updated
    }

    @MainActor private func edit(_ undo: UndoManager?,project replacement: Project? = nil,
                                 _ update: (inout HistoryTimeline) throws -> Void) {
        do {
            guard !restoring else { return }
            if manager == nil, let undo { attachHistory(undo) }
            retryHistory(manager)
            if let manager, historyRestorePending || !manager.isUndoRegistrationEnabled || manager.isUndoing || manager.isRedoing {
                historyIssue = Self.blockedMessage
                return
            }
            var updated = try history ?? HistoryTimeline(data:project.encoded(),tool:Studio.cli)
            let previousCursor = updated.cursor
            try update(&updated)
            guard updated != history else { return }
            let appended = updated.cursor == previousCursor+1
            let rebuilding = !appended && updated.steps != history?.steps
            // Pruning can invalidate existing native callbacks. Refuse before
            // changing either payload when rebuilding would discard other redo.
            if let manager, rebuilding {
                let oldRedo = (history?.steps.count ?? 0) - previousCursor
                guard ready(manager), manager.redoCount == 0 ||
                        (manager.redoCount == oldRedo && ownsNextAction(manager,backwards:false)) else {
                    historyIssue = Self.blockedMessage
                    return
                }
            }
            history = updated
            if let replacement { project = replacement }
            if let manager {
                if appended, let name = updated.undoName {
                    register(manager,name:name,backwards:true)
                } else {
                    // Budget pruning may remove the oldest targets. Never keep
                    // stale undo closures that can reach beyond the new boundary.
                    if rebuilding { seed(manager,from:updated) }
                    owner?.updateChangeCount(.changeDone)
                }
            }
            if !updated.enrolled && !explained {
                explained = true
                offerHistory = true
            }
        } catch { historyIssue = error.localizedDescription }
    }

    @MainActor func change(_ next: Project,undo: UndoManager?,name: String) {
        guard next != project else { return }
        edit(undo,project:next) { timeline in
            let title = name.trimmingCharacters(in:.whitespacesAndNewlines)
            try timeline.record(next.encoded(),op:title.isEmpty ? String(localized:"Edit Project"):title)
        }
    }

    @MainActor func enableHistory() {
        guard history?.enrolled != true else { return }
        edit(nil) { $0.enable() }
        guard history?.enrolled == true else { return }
        explained = true
        offerHistory = false
    }

    @MainActor func setHistoryBudget(_ bytes: Int) {
        edit(nil) { try $0.setBudget(bytes) }
    }

    @MainActor func addReference(_ reference: HistoryReference) {
        edit(nil) { try $0.link(reference) }
    }

    @MainActor func removeReference(role: String) {
        edit(nil) { try $0.unlink(role:role) }
    }
}
