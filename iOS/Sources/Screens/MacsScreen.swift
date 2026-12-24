import AVFoundation
import SwiftUI
import VisionKit

struct MacsScreen: View {
    @Environment(PhoneLink.self) private var link
    @Environment(\.scenePhase) private var phase
    @State private var scanning = false
    @State private var cameraError: String?
    var capture: StoredCapture?

    var body: some View {
        Form {
            if let capture {
                Section("Selected capture") {
                    Text(capture.url.deletingPathExtension().lastPathComponent)
                    Button("Send to Mac", systemImage: "paperplane") { Task { await link.send(capture) } }
                        .disabled(!link.ready).accessibilityIdentifier("send-to-mac")
                }
            }
            Section {
                Button("Scan Pairing Code", systemImage: "qrcode.viewfinder") {
                    Task { await startScanner() }
                }.disabled(link.sending).accessibilityIdentifier("scan-pairing-code")
                if let cameraError { Text(cameraError).foregroundStyle(.red) }
                if let name = link.pairedName {
                    if link.ready { Label("Ready for one transfer to \(name)", systemImage: "checkmark.circle") }
                    else { Label("Looking for \(name) on Wi-Fi…", systemImage: "wifi") }
                }
                if let failure = link.failure {
                    Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                }
                if let status = link.status {
                    HStack {
                        if link.sending { ProgressView() }
                        Text(status)
                    }
                }
            } header: {
                Text("Pair with Neural Light Studio")
            } footer: {
                Text("On the Mac, choose File → Pair iPhone. A code permits one transfer within five minutes. Keep both devices on the same Wi-Fi and approve the capture on the Mac.")
            }
            Section {
                if link.macs.isEmpty {
                    Text("No Mac is paired.").foregroundStyle(.secondary).accessibilityIdentifier("no-macs")
                }
                ForEach(link.macs) { mac in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(mac.name).font(.headline)
                        Text("Certificate \(mac.leafSHA256.prefix(12))…").font(.caption.monospaced())
                        Button("Forget Mac", role: .destructive) { link.revoke(mac) }.disabled(link.sending)
                    }
                }
            } header: {
                Text("Paired Macs")
            } footer: {
                Text("Pairing saves a certificate on this iPhone. Choose a capture in the Library to send it. AirDrop and Files are also available through Share.")
            }
        }
        .navigationTitle("Macs")
        .onAppear { link.browse() }
        .onDisappear { link.stopBrowsing() }
        .onChange(of: phase) {
            if phase == .active { link.browse() }
            if phase == .background { scanning = false; link.stopBrowsing() }
        }
        .sheet(isPresented: $scanning) {
            NavigationStack {
                PairingScanner { result in
                    scanning = false
                    switch result {
                    case .success(let text): link.pair(text)
                    case .failure(let error): cameraError = error.localizedDescription
                    }
                }
                .navigationTitle("Scan Pairing Code")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { scanning = false } }
                }
            }
        }
    }

    private func startScanner() async {
        cameraError = nil
        guard DataScannerViewController.isSupported,
              await AVCaptureDevice.requestAccess(for: .video), DataScannerViewController.isAvailable else {
            cameraError = String(localized: "The camera is unavailable. Check camera access in Settings, or use Share in the Library.")
            return
        }
        scanning = true
    }
}

private struct PairingScanner: UIViewControllerRepresentable {
    let finish: (Result<String, Error>) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(finish: finish) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
                                                recognizesMultipleItems: false, isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        Task { @MainActor [weak scanner, weak coordinator = context.coordinator] in
            guard let scanner, let coordinator, !coordinator.finished else { return }
            do { try scanner.startScanning() } catch { coordinator.report(.failure(error)) }
        }
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {}

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        coordinator.finished = true
        scanner.stopScanning()
    }

    @MainActor final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        private let finish: (Result<String, Error>) -> Void
        var finished = false

        init(finish: @escaping (Result<String, Error>) -> Void) { self.finish = finish }

        func report(_ result: Result<String, Error>) {
            guard !finished else { return }
            finished = true
            finish(result)
        }

        func dataScanner(_ scanner: DataScannerViewController, didAdd added: [RecognizedItem], allItems: [RecognizedItem]) {
            for item in added {
                if case .barcode(let barcode) = item, let text = barcode.payloadStringValue {
                    scanner.stopScanning()
                    report(.success(text))
                    return
                }
            }
        }

        func dataScanner(_ scanner: DataScannerViewController,
                         becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            report(.failure(error))
        }
    }
}
