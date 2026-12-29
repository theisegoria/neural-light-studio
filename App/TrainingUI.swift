import SwiftUI
import StudioKit

// This file is the same in every studio that trains. Only StudioApp.swift connects it: without TrainingDelegate nothing
// is kept on disk and nothing asks, which is what an app wants that only shows the editor.

/// Keeps finished trainings on disk, and asks before quitting ends a running one.
@MainActor final class TrainingDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        TrainedResults.current = TrainedResults(directory:TrainedResults.folder(app:Studio.name))
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // The Dock and logging out wait for the answer. Command-Q can arrive while the main queue is busy with it, and
        // then waiting here would keep the question from ever appearing: that request quits again afterwards.
        let waits = NSAppleEventManager.shared().currentAppleEvent != nil
        let reply = TrainingGuard.shared.quit(waits:waits,asking:TrainingAlerts()) { quits in
            if waits { sender.reply(toApplicationShouldTerminate:quits) } else if quits { sender.terminate(nil) }
        }
        return switch reply {
        case .now: .terminateNow
        case .later: .terminateLater
        case .cancel: .terminateCancel
        }
    }
}

extension TrainingGuard {
    /// Call it before the project gets another input. False if someone would rather go on training.
    func allowsNewInput(in document: StudioDocument) async -> Bool {
        await allows(.replaceInput,in:document,asking:TrainingAlerts())
    }
}

extension RunningTraining {
    /// Call it after an undo or a restored version has changed the input.
    func inputChanged(in document: StudioDocument) {
        guard TrainingGuard.shared.asks(in:document) else { return stopTraining() }
        Task { _ = await TrainingGuard.shared.allows(.inputChanged,in:document,asking:TrainingAlerts()) }
    }
}

/// The questions as standard alerts.
@MainActor struct TrainingAlerts: TrainingQuestions {
    func mayStop(_ question: TrainingQuestion) async -> Bool {
        let alert = NSAlert()
        var text = [String]()
        if question.trainings > 0 {
            switch question.cause {
            case .quit: alert.messageText = String(localized:"Quit while training is running?")
            case .replaceInput: alert.messageText = String(localized:"Change the source while training is running?")
            case .inputChanged: alert.messageText = String(localized:"Stop the training that is running?")
            }
            text.append(question.cause == .inputChanged
                ? String(localized:"The source has changed. If the training goes on, its result is kept with the source it was started with.")
                : String(localized:"The training stops, and its progress is lost."))
        } else {
            alert.messageText = String(localized:"Quit without the trained model?")
        }
        if !question.unsaved.isEmpty {
            text.append(String(localized:"This trained model could not be saved and is lost when you quit: \(question.unsaved.formatted()). Export it first to keep it."))
            if let problem = question.problem { text.append(problem) }
        }
        alert.informativeText = text.joined(separator:"\n\n")
        alert.addButton(withTitle:question.trainings > 0 ? String(localized:"Keep Training") : String(localized:"Cancel"))
        let stop = alert.addButton(withTitle:question.trainings > 0 ? String(localized:"Stop Training") : String(localized:"Quit Anyway"))
        stop.hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }
}

extension View {
    /// Asks before the window of a document closes while it trains.
    func asksBeforeClosing(_ document: StudioDocument) -> some View { modifier(AsksBeforeClosing(document:document)) }
}

private struct AsksBeforeClosing: ViewModifier {
    let document: StudioDocument
    func body(content: Content) -> some View {
        content.dismissalConfirmationDialog("Close this window while training is running?",
                                            shouldPresent:TrainingGuard.shared.asks(in:document)) {
            Button("Stop Training",role:.destructive) { TrainingGuard.shared.stop(in:document) }
            Button("Keep Training",role:.cancel) {}
        } message: { Text("The training stops, and its progress is lost.") }
    }
}

/// What is kept for the project on the Train page: the model of these settings, or that the shown run had others.
/// Below it, what needs a person: a result that could not be saved, or too many that were never exported.
struct KeptModelNote: View {
    let project: Project
    /// The run on the page.
    var shown: UUID?
    /// The project with the settings of that run.
    var settings: @Sendable (Project) -> Project? = { _ in nil }

    private enum Kept: Equatable { case none, ready(exported: Bool), otherSettings }
    private struct Inputs: Equatable { let project: Project; let shown: UUID?; let revision: Int }
    @State private var kept = Kept.none
    @State private var revision = 0
    @State private var unsaved = [TrainedResults.Entry]()
    @State private var problem: String?
    @State private var extra = [TrainedResults.Entry]()
    @State private var confirming = false
    @State private var failure: String?
    /// How much there was when someone chose Later. The question returns after another tenth of the limit.
    @MainActor private static var postponed: (count: Int, bytes: Int)?

    var body: some View {
        if let results = TrainedResults.current {
            VStack(alignment:.leading,spacing:8) {
                switch kept {
                case .none: EmptyView()
                case .ready(false): note("The trained model for these settings is kept.","tray.full")
                case .ready(true): note("The trained model for these settings is kept and was exported.","tray.full")
                case .otherSettings: note("This run’s model was trained with other settings. It is kept: restore the settings to use it.","tray.full")
                }
                if !unsaved.isEmpty {
                    note("A trained model could not be saved and is only in memory. Export it before you quit.","exclamationmark.triangle")
                    if let problem { Text(problem).font(.caption).foregroundStyle(.secondary) }
                    Button("Try Again") { Task.detached { if results.saveUnsaved() { await update() } } }.controlSize(.small)
                }
                if !extra.isEmpty {
                    note("Trained models that were never exported take up too much room.","externaldrive.badge.exclamationmark")
                    HStack {
                        Button("Move Oldest to Trash…") { confirming = true }
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(extra.compactMap(\.file)) }
                        Button("Later") { postpone(results) }
                    }.controlSize(.small)
                }
                if let failure { Text(failure).font(.caption).foregroundStyle(.secondary) }
            }
            .frame(maxWidth:.infinity,alignment:.leading)
            .task(id:Inputs(project:project,shown:shown,revision:revision)) { await look(results) }
            .onReceive(NotificationCenter.default.publisher(for:TrainedResults.changed).receive(on:RunLoop.main)) { _ in update() }
            .confirmationDialog("Move the oldest trained models to the Trash?",isPresented:$confirming) {
                Button("Move to Trash",role:.destructive) { discard(results) }
            } message: { Text("They were never exported: \(names)") }
        }
    }

    private func note(_ text: LocalizedStringKey,_ symbol: String) -> some View {
        Label(text,systemImage:symbol).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
    }

    private var names: String {
        extra.map { "\($0.name) (\($0.finished.formatted(date:.abbreviated,time:.shortened)), \($0.bytes.formatted(.byteCount(style:.file))))" }
            .formatted()
    }

    private func update() { revision += 1 }

    private func look(_ results: TrainedResults) async {
        let project = project, settings = settings
        // The inputs are hashed and the folder is read away from the window.
        let found = await Task.detached(priority:.utility) { () -> (Kept,[TrainedResults.Entry],String?,[TrainedResults.Entry],Int,Int) in
            let entries = results.entries
            func entry(_ project: Project?) -> TrainedResults.Entry? {
                guard let key = try? project?.trainingKey() else { return nil }
                return entries.first { $0.key == key }
            }
            var kept = Kept.none
            if !entries.isEmpty {
                if let entry = entry(project) { kept = .ready(exported:entry.exported) }
                else if entry(settings(project)) != nil { kept = .otherSettings }
            }
            return (kept,results.unsaved,results.problem,results.overflow(),entries.count,entries.reduce(0) { $0+$1.bytes })
        }.value
        guard !Task.isCancelled else { return }
        (kept,unsaved,problem) = (found.0,found.1,found.2)
        extra = found.3
        if let old = Self.postponed, found.4 < old.count + max(1,results.maximumCount/10), found.5 < old.bytes + results.maximumBytes/10 { extra = [] }
    }

    private func postpone(_ results: TrainedResults) {
        extra = []
        Task {
            Self.postponed = await Task.detached { let all = results.entries; return (all.count,all.reduce(0) { $0+$1.bytes }) }.value
        }
    }

    private func discard(_ results: TrainedResults) {
        do { try results.moveToTrash(extra); failure = nil }
        catch { failure = error.localizedDescription }
    }
}
