import CaptureTransfer
import CompanionLink
import CoreImage.CIFilterBuiltins
import StudioKit
import SwiftUI

/// One listener per pairing window. Closing the window declines pending offers
/// and invalidates the displayed token. No listener is set up at app launch.
@MainActor @Observable final class PhoneInbox {
    static let folder = URL.applicationSupportDirectory.appending(path: Studio.name, directoryHint: .isDirectory)
    static let inbox = folder.appending(path: "Captures", directoryHint: .isDirectory)
    private static let identityFolder = folder.appending(path: "LinkIdentity", directoryHint: .isDirectory)
    private static let secrets = KeychainSecretStore(service: Studio.identifier + ".companion-link")

    struct Pending: Identifiable {
        let id = UUID()
        let offer: LinkOffer
        let answer: CheckedContinuation<Bool, Never>
    }

    private var host: LinkHost?
    private var generation = UUID()
    private(set) var starting = false
    private(set) var image: NSImage?
    private(set) var expires: Date?
    private(set) var pending: Pending?
    private(set) var failure: String?
    private(set) var latest: URL?
    var listening: Bool { host != nil }

    private static var instance: UUID {
        let key = "companionLinkInstance"
        if let text = UserDefaults.standard.string(forKey: key), let id = UUID(uuidString: text) { return id }
        let value = UUID()
        UserDefaults.standard.set(value.uuidString, forKey: key)
        return value
    }

    func begin() async {
        guard !starting, pending == nil else { return }
        failure = nil
        if let host {
            host.revokePairingCodes()
            show(host.newPairingCode())
            return
        }
        starting = true
        let id = generation
        defer { if id == generation { starting = false } }
        do {
            let identity = try await Self.prepareIdentity(folder: Self.identityFolder, inbox: Self.inbox,
                                                          secrets: Self.secrets)
            guard id == generation, !Task.isCancelled else { return }
            let config = LinkHost.Configuration(instance: Self.instance, studio: Studio.cli,
                                                name: Host.current().localizedName,
                                                accepts: CaptureTransfer.accepts, inbox: Self.inbox)
            let listener = LinkHost(identity: identity.identity, leafSHA256: identity.leafSHA256,
                                    configuration: config) { [weak self] offer in
                await self?.review(offer, generation: id) ?? false
            }
            listener.onBundle { [weak self] url, offer in
                Task { @MainActor [weak self] in
                    await self?.receive(url, offer: offer, generation: id)
                }
            }
            try await listener.start()
            guard id == generation, !Task.isCancelled else { listener.stop(); return }
            host = listener
            show(listener.newPairingCode())
        } catch {
            if id == generation { failure = error.localizedDescription }
        }
    }

    @concurrent private static func prepareIdentity(folder: URL, inbox: URL, secrets: KeychainSecretStore) async throws -> LinkIdentity {
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return try LinkIdentity.loadOrCreate(folder: folder, secrets: secrets, commonName: Studio.name + " Companion Link")
    }

    private func show(_ code: PairingCode) {
        image = nil
        expires = nil
        let generator = CIFilter.qrCodeGenerator()
        do { generator.message = try code.encoded() }
        catch { failure = error.localizedDescription; return }
        generator.correctionLevel = "M"
        guard let pixels = generator.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else {
            failure = String(localized: "Could not draw a pairing code.")
            return
        }
        let rep = NSCIImageRep(ciImage: pixels)
        let picture = NSImage(size: rep.size)
        picture.addRepresentation(rep)
        image = picture
        expires = code.expiration
    }

    private func review(_ offer: LinkOffer, generation id: UUID) async -> Bool {
        guard id == generation, listening, pending == nil, offer.kind == .bundle,
              offer.format == CaptureTransfer.format, offer.files.contains(where: { $0.path == "manifest.json" })
        else { return false }
        return await withCheckedContinuation { continuation in
            let request = Pending(offer: offer, answer: continuation)
            pending = request
            Task { [weak self, requestID = request.id] in
                try? await Task.sleep(for: .seconds(CompanionLink.approvalSeconds))
                self?.answer(requestID, approve: false)
            }
        }
    }

    func answer(_ id: UUID, approve: Bool) {
        guard let current = pending, current.id == id else { return }
        pending = nil
        current.answer.resume(returning: approve)
        if let host { show(host.newPairingCode()) }
    }

    private func receive(_ url: URL, offer: LinkOffer, generation id: UUID) async {
        do {
            try await Self.validate(url, offer: offer)
            guard id == generation else { return }
            failure = nil
            latest = url
        } catch {
            if id == generation { failure = error.localizedDescription }
        }
    }

    @concurrent private static func validate(_ url: URL, offer: LinkOffer) async throws {
        try CaptureTransfer(bundle: url).verify(offer)
    }

    func stop() {
        generation = UUID()
        starting = false
        host?.stop()
        host = nil
        image = nil
        expires = nil
        pending?.answer.resume(returning: false)
        pending = nil
    }

    func reset() {
        stop()
        do { try LinkIdentity.reset(folder: Self.identityFolder, secrets: Self.secrets) }
        catch { failure = error.localizedDescription }
    }
}

struct PairPhoneWindow: View {
    @State private var inbox = PhoneInbox()
    @State private var confirming = false

    var body: some View {
        HStack(alignment: .top, spacing: 24) {
            VStack(spacing: 12) {
                if let image = inbox.image, let expiry = inbox.expires {
                    Image(nsImage: image).interpolation(.none).resizable()
                        .frame(width: 244, height: 244).padding(16).background(.white)
                        .accessibilityLabel("Pairing code")
                    TimelineView(.periodic(from: .now, by: 1)) { timeline in
                        if timeline.date < expiry {
                            HStack {
                                Text("One transfer until")
                                Text(expiry, style: .time).monospacedDigit()
                            }
                        } else { Text("Code expired") }
                    }
                    .font(.callout)
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10).fill(.quaternary)
                        if inbox.starting { ProgressView("Preparing the secure link…") }
                        else { Label("Not listening", systemImage: "wifi.slash") }
                    }.frame(width: 276, height: 276)
                }
            }
            VStack(alignment: .leading, spacing: 12) {
                Text("Pair Light Reference").font(.title2.bold())
                Text("On the iPhone, open Light Reference and choose Library → Macs → Scan Pairing Code. Select a capture and choose Send to Mac.")
                Text("Stay on the same Wi-Fi. Each transfer requires your approval. Closing this window stops new connections.")
                    .foregroundStyle(.secondary)
                HStack {
                    Button("New Code") { Task { await inbox.begin() } }
                        .disabled(inbox.starting || inbox.pending != nil)
                    Button("Stop Listening") { inbox.stop() }.disabled(!inbox.listening && !inbox.starting)
                }
                Divider()
                Text("To use a capture, choose File → Import Received Capture… in the studio.")
                if let latest = inbox.latest {
                    Button("Show Latest in Finder") { NSWorkspace.shared.activateFileViewerSelecting([latest]) }
                }
                if let failure = inbox.failure {
                    Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.red).font(.callout)
                }
                Button("Reset Pairing…", role: .destructive) { confirming = true }
                    .controlSize(.small).disabled(inbox.starting || inbox.pending != nil)
                    .confirmationDialog("Require all phones to pair again?", isPresented: $confirming) {
                        Button("Reset Pairing", role: .destructive) { inbox.reset() }
                    }
            }
            .frame(width: 330, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(24)
        .task { await inbox.begin() }
        .onDisappear { inbox.stop() }
        .sheet(item: Binding(get: { inbox.pending }, set: { _ in })) { request in
            VStack(alignment: .leading, spacing: 14) {
                Text("Accept this capture from the iPhone?").font(.headline)
                Text(request.offer.captureId ?? "").monospaced().textSelection(.enabled)
                LabeledContent("Files", value: request.offer.files.count.formatted())
                LabeledContent("Size", value: request.offer.totalBytes.formatted(.byteCount(style: .file)))
                Text("The capture stays in the local inbox. Importing makes a separate copy in the project folder.")
                    .foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("Decline", role: .cancel) { inbox.answer(request.id, approve: false) }
                        .keyboardShortcut(.cancelAction)
                    Button("Accept") { inbox.answer(request.id, approve: true) }.keyboardShortcut(.defaultAction)
                }
            }
            .padding(20).frame(width: 422)
            .interactiveDismissDisabled()
        }
    }
}
