import CaptureTransfer
import CompanionLink
import Foundation
import Observation

/// A certificate pin persists. A single-use token lives only in memory, and
/// discovery starts only when the user needs a Mac for an active pairing.
@MainActor @Observable final class PhoneLink {
    private let trusted: TrustedMacs
    private var browser: LinkBrowser?
    private var code: PairingCode?
    private var expiryTask: Task<Void, Never>?
    private var peers = [LinkPeer]()
    private(set) var macs = [TrustedMac]()
    private(set) var sending = false
    private(set) var status: String?
    private(set) var failure: String?

    init(store: any LinkSecretStore = KeychainSecretStore(service: "io.github.theisegoria.neurallightstudio.capture.link")) {
        trusted = TrustedMacs(store: store)
        do { macs = try trusted.all() } catch { failure = error.localizedDescription }
    }

    var pairedName: String? { code.map { $0.name ?? "Mac" } }

    private var target: LinkPeer? {
        guard let code else { return nil }
        return peers.first { $0.instance == code.instance && $0.studio == CaptureTransfer.studio
            && $0.accepts.contains(CaptureTransfer.format) }
    }
    var ready: Bool { target != nil && !sending }

    func browse() {
        guard browser == nil, code != nil else { return }
        let next = LinkBrowser()
        browser = next
        next.start { [weak self, weak next] found in
            Task { @MainActor in
                guard let self, let next, self.browser === next else { return }
                self.peers = found
            }
        }
    }

    func stopBrowsing() {
        browser?.stop()
        browser = nil
        peers = []
    }

    private func clearCode() {
        expiryTask?.cancel()
        expiryTask = nil
        code = nil
        stopBrowsing()
    }

    func pair(_ text: String) {
        guard !sending else { return }
        clearCode()
        status = nil
        do {
            let next = try CaptureTransfer.pairingCode(text)
            _ = try trusted.trust(next)
            macs = try trusted.all()
            code = next
            failure = nil
            browse()
            let lifetime = min(CompanionLink.pairingSeconds, max(0, next.expiration?.timeIntervalSinceNow ?? 0))
            expiryTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(lifetime)) } catch { return }
                self?.clearCode()
                self?.failure = String(localized: "The pairing code expired. Scan a new one on the Mac.")
            }
        } catch { failure = error.localizedDescription }
    }

    func revoke(_ mac: TrustedMac) {
        guard !sending else { return }
        do {
            try trusted.revoke(mac.leafSHA256)
            if mac.leafSHA256 == code?.leafSHA256 { clearCode() }
            macs = try trusted.all()
            failure = nil
            status = String(localized: "Mac removed. Scan a new code to pair again.")
        } catch { failure = error.localizedDescription }
    }

    func send(_ capture: StoredCapture) async {
        guard !sending, let peer = target, let code else { return }
        sending = true
        failure = nil
        status = String(localized: "Checking capture files…")
        defer { sending = false }
        do {
            let transfer = try await Self.checked(capture)
            try code.validate()
            guard try trusted.isTrusted(code.leafSHA256), self.code == code else {
                throw LinkError("Pair this Mac again before sending a capture.")
            }
            clearCode()
            status = String(localized: "Waiting for Mac approval and delivery…")
            let ack = try await LinkClient.send(bundle: transfer.bundle, format: CaptureTransfer.format,
                                                captureId: transfer.captureId, files: transfer.files,
                                                to: peer.endpoint, code: code)
            guard ack.captureId == transfer.captureId else {
                throw LinkError("The Mac did not confirm this capture.")
            }
            status = String(localized: "Delivered to the Mac inbox. Import it in Neural Light Studio.")
        } catch {
            status = nil
            failure = error.localizedDescription
        }
    }

    @concurrent private static func checked(_ capture: StoredCapture) async throws -> CaptureTransfer {
        let transfer = try CaptureTransfer(bundle: capture.checkedURL())
        guard transfer.captureId == capture.manifest.captureId,
              transfer.files.first?.sha256 == capture.manifestSHA256,
              try capture.checkedURL() == transfer.bundle else {
            throw LinkError("The capture changed. Select it again in the Library.")
        }
        return transfer
    }
}
