import SwiftUI
import StudioKit

private struct ReferenceCheck: Equatable {
    let file: URL?
    let links: [HistoryReference]
    let active: Bool
    let request: Int
}

extension View {
    func studioHistory(_ document: StudioDocument) -> some View {
        modifier(StudioHistoryActivation(document:document))
    }
}

private struct StudioHistoryActivation: ViewModifier {
    let document: StudioDocument
    @Environment(\.undoManager) private var undo
    @Environment(\.scenePhase) private var phase

    func body(content: Content) -> some View {
        let check = ReferenceCheck(file:document.configuration?.fileURL,links:document.history?.references ?? [],
                                   active:phase == .active,request:document.referenceRefresh)
        content
            .onChange(of:undo,initial:true) { document.attachHistory(undo) }
            .onChange(of:document.restoreGeneration) { document.attachHistory(undo) }
            .onChange(of:phase) { if phase == .active { document.retryHistory(undo) } }
            .onReceive(NotificationCenter.default.publisher(for:UndoManager.DidCloseUndoGroupMessage.name,object:undo)) { _ in
                guard document.historyRestorePending else { return }
                // The manager posts before returning from endUndoGrouping.
                Task { @MainActor in document.retryHistory(undo) }
            }
            .task(id:check) {
                guard check.active else { return }
                let values = await Self.status(check)
                if !Task.isCancelled { document.referenceStatus = values }
            }
            .safeAreaInset(edge:.bottom,spacing:0) {
                if document.offerHistory {
                    HStack(spacing:12) {
                        Image(systemName:"clock.arrow.circlepath")
                        VStack(alignment:.leading,spacing:3) {
                            Text("Keep undo history after closing?").font(.headline)
                            Text("The next save will include previous edits, deleted data and relative links in this project. Its size can grow. Runtime exports stay unchanged.")
                                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                        }
                        Spacer()
                        Button("Not Now") { document.offerHistory = false }
                        Button("Keep History") { document.enableHistory() }.buttonStyle(.borderedProminent)
                    }
                    .padding(12).background(.bar)
                }
            }
            .alert("Project History",isPresented:Binding(get:{document.historyIssue != nil},
                set:{ if !$0 { document.historyIssue = nil } })) {
                    Button("OK") { document.historyIssue = nil }
            } message: { Text(verbatim:NSLocalizedString(document.historyIssue ?? "",comment:"Project history error")) }
    }

    @concurrent private static func status(_ input: ReferenceCheck) async -> [String:String] {
        guard let file = input.file else { return [:] }
        var result = [String:String]()
        for reference in input.links where !Task.isCancelled {
            result[reference.role] = reference.status(relativeTo:file)
        }
        return result
    }
}

struct StudioHistoryButton: View {
    let document: StudioDocument
    @State private var presented = false
    @State private var selecting = false
    @State private var replacing: HistoryReference?
    @State private var role = ""
    @State private var checking = false
    @State private var proposedBudget = 0
    @Environment(\.undoManager) private var undo

    private var attention: Bool {
        !(document.history?.warnings.isEmpty ?? true) ||
        document.referenceStatus.values.contains { $0 != "current" }
    }

    var body: some View {
        Button("Project History",systemImage:attention ? "exclamationmark.triangle":"clock.arrow.circlepath") {
            presented.toggle()
        }
        .help(attention ? Text("Project history needs attention"):Text("Review changes and linked files"))
        .popover(isPresented:$presented) {
            panel
                .onAppear { document.retryHistory(undo); document.referenceRefresh += 1 }
        }
        .fileImporter(isPresented:$selecting,allowedContentTypes:[.data,.folder]) { response in
            do { choose(try response.get()) }
            catch { if (error as NSError).code != NSUserCancelledError { document.historyIssue = error.localizedDescription } }
        }
    }

    private var panel: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Text("Project History").font(.headline)
                Spacer()
                if let timeline = document.history {
                    Text(LocalizedStringKey(timeline.enrolled ? "Saved with project":"This session only"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let history = document.history {
                if !history.enrolled {
                    Text("Keep previous edits and deleted data in this project on the next save. Review history before sharing a copy.")
                        .font(.callout).fixedSize(horizontal:false,vertical:true)
                    Button("Keep History") { document.enableHistory() }
                }
                ForEach(history.warnings,id:\.self) { message in
                    Label(NSLocalizedString(message,comment:"Project history warning"),systemImage:"exclamationmark.triangle").foregroundStyle(.orange).font(.callout)
                }
                HStack {
                    Button("Undo",systemImage:"arrow.uturn.backward") { document.performHistoryMove(undo,backwards:true) }
                        .disabled(history.undoName == nil || undo == nil)
                    Button("Redo",systemImage:"arrow.uturn.forward") { document.performHistoryMove(undo,backwards:false) }
                        .disabled(history.redoName == nil || undo == nil)
                    Spacer()
                    Text("\(history.cursor) of \(history.steps.count) edits").font(.caption.monospacedDigit())
                }
                if !history.steps.isEmpty {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment:.leading,spacing:6) {
                                ForEach(history.steps.indices,id:\.self) { i in
                                    let step = history.steps[i]
                                    let title = StudioDocument.historyAction(step.op)
                                    HStack {
                                        Image(systemName:i < history.cursor ? "checkmark.circle.fill":"circle")
                                            .foregroundStyle(i < history.cursor ? Color.accentColor:Color.secondary)
                                        Text(verbatim:title).lineLimit(1).help(title)
                                        Spacer()
                                        Text(verbatim:"#\(step.seq)").font(.caption.monospacedDigit())
                                    }.id(i)
                                }
                            }
                        }.frame(maxHeight:134)
                        .onChange(of:history.cursor,initial:true) {
                            proxy.scrollTo(max(0,history.cursor-1),anchor:.center)
                        }
                    }
                }
                if history.enrolled {
                    Divider()
                    storage(history)
                    Divider()
                    files(history)
                }
            }
        }.padding(16).frame(width:405)
    }

    private func size(_ n: Int) -> String {
        ByteCountFormatter.string(fromByteCount:Int64(n),countStyle:.binary)
    }

    @ViewBuilder private func storage(_ history: HistoryTimeline) -> some View {
        let budgets = Set([history.budget,64<<20,256<<20,512<<20,1<<30,HistoryTimeline.maximumBudget]).sorted()
        HStack {
            Text("Stored once · \(size(history.storedBytes))").font(.callout)
            Spacer()
            Picker("Budget",selection:Binding(get:{proposedBudget == 0 ? history.budget:proposedBudget},set:{proposedBudget = $0})) {
                ForEach(budgets,id:\.self) { bytes in Text(size(bytes)).tag(bytes) }
            }.fixedSize()
            .onChange(of:history.budget,initial:true) { proposedBudget = history.budget }
        }
        if proposedBudget != 0 && proposedBudget != history.budget {
            Text("Reducing the limit can permanently remove the oldest steps. The original and current versions are kept.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            Button("Apply Budget") { document.setHistoryBudget(proposedBudget) }
        }
        if history.storedBytes > history.budget {
            Label("Retained data exceeds the budget.",systemImage:"exclamationmark.triangle").font(.caption)
        }
    }

    private func status(_ item: HistoryReference) -> LocalizedStringKey {
        switch document.referenceStatus[item.role] {
        case "current": "Current"
        case "changed": "Changed"
        case "missing": "Missing"
        case "unsafe": "Unavailable"
        default: "Checking…"
        }
    }

    @ViewBuilder private func files(_ history: HistoryTimeline) -> some View {
        HStack {
            Text("Linked files").font(.subheadline.bold())
            Spacer()
            if checking { ProgressView().controlSize(.small) }
            Button("Check Now",systemImage:"arrow.clockwise") { document.referenceRefresh += 1 }
                .buttonStyle(.borderless)
        }
        if document.configuration?.fileURL == nil {
            Text("Save this project before linking local files.").font(.caption)
        } else {
            if !history.references.isEmpty {
                ScrollView {
                    VStack(alignment:.leading,spacing:8) {
                        ForEach(history.references,id:\.role) { item in
                            HStack {
                                VStack(alignment:.leading) {
                                    Text(verbatim:item.role).font(.callout.bold())
                                    Text(verbatim:item.path).lineLimit(1).truncationMode(.middle).help(item.path)
                                }
                                Spacer()
                                Text(status(item)).foregroundStyle(document.referenceStatus[item.role] == "current" ? Color.secondary:Color.orange)
                                Button("Relink…") { select(item) }.disabled(checking)
                                Button("Unlink",systemImage:"minus.circle") { document.removeReference(role:item.role) }
                                    .labelStyle(.iconOnly).disabled(checking)
                            }
                        }
                    }
                }.font(.caption).frame(maxHeight:118)
            }
            HStack {
                TextField("Role",text:$role)
                Button("Link File…") { select(nil) }
                    .disabled(checking || role.isEmpty || history.references.contains { $0.role == role })
            }
            Text("Choose a file or a folder with manifest.json inside the project folder. Relinking accepts its current contents.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        }
    }

    private func select(_ item: HistoryReference?) {
        replacing = item
        presented = false
        selecting = true
    }

    private func choose(_ file: URL) {
        guard let project = document.configuration?.fileURL, let history = document.history else { return }
        let id = history.projectId, previous = replacing, key = previous?.role ?? role
        checking = true
        Task {
            defer { checking = false }
            do {
                let reference = try await Self.prepare(file,project:project,previous:previous,role:key)
                guard project == document.configuration?.fileURL, id == document.history?.projectId,
                      previous == document.history?.references.first(where:{ $0.role == key }) else {
                    throw StudioError(verbatim:String(localized:"This link changed during validation. Try again."))
                }
                document.addReference(reference)
                if document.historyIssue == nil { role = ""; presented = true }
            } catch { document.historyIssue = error.localizedDescription }
        }
    }

    @concurrent private static func prepare(_ file: URL,project: URL,previous: HistoryReference?,role: String) async throws -> HistoryReference {
        let access = file.startAccessingSecurityScopedResource()
        defer { if access { file.stopAccessingSecurityScopedResource() } }
        if let previous { return try previous.relink(file:file,relativeTo:project) }
        return try HistoryReference.make(file:file,relativeTo:project,kind:file.pathExtension.isEmpty ? "asset":file.pathExtension,role:role)
    }
}
