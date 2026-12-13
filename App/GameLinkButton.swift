import SwiftUI
import UniformTypeIdentifiers
import StudioKit

/// Deliver only snapshots the system has actually finished writing.
struct LinkDocumentWriter: DocumentWriter {
    let writer: FileWrapperDocumentWriter<Project>
    let session: GameLinkSession

    init(configuration: sending DocumentWriteConfiguration, session: GameLinkSession) {
        self.session = session
        writer = FileWrapperDocumentWriter<Project>(configuration) { project, _ in
            FileWrapper(regularFileWithContents: try project.encoded())
        }
    }

    @concurrent func write(snapshot: sending Project, to destination: sending URL,
                           previous: sending Project?, progress: consuming Subprogress) async throws {
        try await writer.write(snapshot:snapshot,to:destination,previous:previous,progress:progress)
        await session.saved(snapshot)
    }
}

@MainActor @Observable final class GameLinkSession {
    var channel = "preview" { didSet { if channel != oldValue { automatic = false } } }
    var assetID = "sample" { didSet { if assetID != oldValue { automatic = false } } }
    var automatic = false {
        didSet {
            if !automatic { cancelAutomatic() }
        }
    }
    var scatter = false { didSet { if scatter != oldValue { automatic = false } } }
    var receipt: StudioLink.Ticket?
    var acknowledgement: StudioLink.Acknowledgement?
    var receiptChannel = ""
    var issue: String?
    var working: Bool { manualBusy || autoBusy }
    private var manualBusy = false
    private var autoBusy = false
    var scheduled = false
    @ObservationIgnored private var manualTask: Task<Void,Never>?
    @ObservationIgnored private var autoTask: Task<Void,Never>?
    @ObservationIgnored private var generation = 0
    nonisolated init() {}

    deinit { autoTask?.cancel(); manualTask?.cancel() }

    var valid: Bool { StudioLink.validName(channel) && StudioLink.validName(assetID) }

    private func cancelAutomatic() {
        generation += 1
        autoTask?.cancel()
        autoTask = nil
        scheduled = false
        autoBusy = false
    }

    private func accepted(_ ticket: StudioLink.Ticket, channel: String) {
        receipt = ticket
        receiptChannel = channel
        acknowledgement = nil
        issue = nil
    }

    func saved(_ project: Project) {
        guard automatic && valid else { return }
        cancelAutomatic()
        let token = generation
        let target = channel, key = assetID, layers = scatter
        let pendingManual = manualTask
        scheduled = true
        autoTask = Task { [weak self] in
            defer {
                if self?.generation == token {
                    self?.autoBusy = false
                    self?.scheduled = false
                }
            }
            do {
                try await Task.sleep(for:.milliseconds(500))
                await pendingManual?.value
                try Task.checkCancellation()
                guard self?.generation == token else { return }
                self?.scheduled = false
                self?.autoBusy = true
                let ticket = try await Self.deliver(project,file:nil,channel:target,id:key,scatter:layers)
                guard self?.generation == token else { return }
                self?.accepted(ticket,channel:target)
            } catch {
                if self?.generation == token && !(error is CancellationError) { self?.issue = error.localizedDescription }
            }
        }
    }

    func send(_ project: Project, from file: URL? = nil) {
        guard !manualBusy else { return }
        guard valid else { issue = String(localized:"Enter a valid channel and asset ID."); return }
        cancelAutomatic()
        let target = channel, key = assetID, layers = scatter
        manualBusy = true
        issue = nil
        manualTask = Task { [weak self] in
            defer { self?.manualBusy = false }
            do {
                let ticket = try await Self.deliver(project,file:file,channel:target,id:key,scatter:layers)
                self?.accepted(ticket,channel:target)
            } catch {
                if !(error is CancellationError) { self?.issue = error.localizedDescription }
            }
        }
    }

    @concurrent private static func deliver(_ project: Project, file: URL?, channel: String,
                                            id: String, scatter: Bool) async throws -> StudioLink.Ticket {
        if let file {
            let scope = file.startAccessingSecurityScopedResource()
            defer { if scope { file.stopAccessingSecurityScopedResource() } }
            return try StudioLink.send(file,channel:channel,id:id,tool:Studio.cli,scatter:scatter)
        }
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("studio-send-"+UUID().uuidString)
        try fm.createDirectory(at:scratch,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        defer { try? fm.removeItem(at:scratch) }
        let rules = Studio.cli == "haptic-composer"
        let ext = rules ? Studio.projectExtension : Engine.outputExtension
        let asset = scratch.appendingPathComponent("snapshot."+ext)
        if rules { try project.encoded().write(to:asset,options:.withoutOverwriting) }
        else { try Engine.export(project,to:asset) }
        try Task.checkCancellation()
        return try StudioLink.send(asset,channel:channel,id:id,tool:Studio.cli,scatter:scatter)
    }

    func observeReceipt() async {
        guard let seq = receipt?.seq, acknowledgement == nil else { return }
        let channel = receiptChannel
        while !Task.isCancelled {
            do {
                let reply = try await Self.readAck(channel,seq)
                guard !Task.isCancelled, receipt?.seq == seq, receiptChannel == channel else { return }
                if let reply { acknowledgement = reply; return }
                try await Task.sleep(for:.milliseconds(500))
            } catch {
                if !Task.isCancelled { issue = error.localizedDescription }
                return
            }
        }
    }

    @concurrent private static func readAck(_ channel: String,_ seq: UInt64) async throws -> StudioLink.Acknowledgement? {
        try StudioLink.status(channel:channel,sequence:seq)
    }
}

struct GameLinkButton: View {
    let document: StudioDocument
    @State private var presented = false
    @State private var picking = false
    @State private var choices: [String] = []
    private var session: GameLinkSession { document.gameLink }
    private var terrain: Bool { Studio.cli == "terrain-studio" }
    private var extensions: [UTType] {
        if terrain { return [.folder] }
        let kinds: [String]
        switch Studio.cli {
        case "haptic-composer": kinds = ["hapticrules"]
        case "neural-light": kinds = ["nlight","nlightcurves"]
        case "svo-bake": kinds = ["svo","svoedits"]
        case "face-animation": kinds = ["facetrack","facestyle"]
        default: kinds = [Engine.outputExtension]
        }
        return kinds.map { UTType(filenameExtension:$0) ?? .data }
    }

    var body: some View {
        Button("Send to Game",systemImage:"paperplane") { presented.toggle() }
            .help("Send an asset to a local development build")
            .keyboardShortcut("l",modifiers:[.command,.option])
            .popover(isPresented:$presented) { panel }
            .fileImporter(isPresented:$picking,allowedContentTypes:extensions) { result in
                defer { presented = true }
                do { session.send(document.project,from:try result.get()) }
                catch { if (error as NSError).code != NSUserCancelledError { session.issue = error.localizedDescription } }
            }
    }

    private var panel: some View {
        @Bindable var link = session
        return VStack(alignment:.leading,spacing:12) {
            Text("Send to Game").font(.headline)
            HStack {
                TextField("Channel",text:$link.channel)
                Menu("Channels") {
                    ForEach(choices,id:\.self) { name in
                        Button { link.channel = name } label: { Text(verbatim:name) }
                    }
                }.fixedSize()
            }
            TextField("Asset ID",text:$link.assetID)
            if terrain {
                Toggle("Send scatter layers only",isOn:$link.scatter)
                if !link.scatter {
                    Label("Simulation change. Apply only on the authoritative host.",systemImage:"exclamationmark.triangle")
                        .foregroundStyle(.orange).font(.callout)
                }
            }
            Toggle("Send on save",isOn:$link.automatic).disabled(!link.valid && !link.automatic)
            Text("Local folder only. Use letters, digits, hyphens or underscores. Automatic sending ends when you close this document.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            HStack {
                Button("Send File…") { presented = false; picking = true }
                Spacer()
                if link.working || link.scheduled { ProgressView().controlSize(.small) }
                Button("Send Now") { link.send(document.project) }.keyboardShortcut(.defaultAction)
            }.disabled(!link.valid || link.working)
            if let receipt = link.receipt {
                Divider()
                Text(verbatim:"\(link.receiptChannel)  /  \(receipt.assetId)  ·  #\(receipt.seq)")
                    .font(.caption.monospaced()).textSelection(.enabled)
                if let ack = link.acknowledgement {
                    Label(ack.status == "applied" ? "Applied" : "Rejected",
                          systemImage:ack.status == "applied" ? "checkmark.circle" : "xmark.circle")
                    if !ack.message.isEmpty { Text(verbatim:ack.message).font(.callout) }
                } else { Text("Waiting for the host").foregroundStyle(.secondary) }
            }
            if let message = link.issue { Text(verbatim:message).font(.callout).foregroundStyle(.red).textSelection(.enabled) }
        }
        .padding(18).frame(width:345)
        .task { choices = StudioLink.channels() }
        .task(id:link.receiptChannel+"#"+String(link.receipt?.seq ?? 0)) { await link.observeReceipt() }
    }
}
