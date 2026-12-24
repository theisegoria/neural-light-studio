import CompanionFormat
import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers

private struct CaptureShare: Transferable {
    let capture: StoredCapture

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: UTType(exportedAs: CaptureBundle.format, conformingTo: .package)) { item in
            SentTransferredFile(try item.capture.checkedURL())
        }
    }
}

struct LibraryScreen: View {
    @Environment(AppModel.self) private var model
    @State private var libraryError: String?
    var showReview: () -> Void

    var body: some View {
        NavigationStack {
            List {
                if let libraryError { Text(libraryError).foregroundStyle(.red) }
                if model.store.captures.isEmpty {
                    Text("No captures on this iPhone yet.").foregroundStyle(.secondary)
                }
                ForEach(model.store.captures) { capture in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(capture.url.deletingPathExtension().lastPathComponent).font(.headline)
                        Text("\(capture.created.formatted(date: .abbreviated, time: .shortened)) · \(capture.shots) shot\(capture.shots == 1 ? "" : "s") · \(ByteCountFormatter.string(fromByteCount: Int64(capture.bytes), countStyle: .file))")
                            .font(.footnote).foregroundStyle(.secondary)
                        HStack {
                            Button("Review") {
                                if model.open(capture) { libraryError = nil; showReview() }
                                else { libraryError = model.message }
                            }
                                .accessibilityIdentifier("review-" + capture.id)
                            Spacer()
                            // The bundle is a folder with a declared package type, so the
                            // share sheet sends it whole through AirDrop or Files.
                            ShareLink("Share", item: CaptureShare(capture: capture),
                                      preview: SharePreview(capture.url.lastPathComponent))
                                .accessibilityIdentifier("send-" + capture.id)
                        }
                        .buttonStyle(.bordered)
                        NavigationLink("Send to Mac") { MacsScreen(capture: capture) }
                            .accessibilityIdentifier("local-send-" + capture.id)
                    }
                    .accessibilityIdentifier("capture-row")
                    .swipeActions {
                        Button("Delete", role: .destructive) {
                            do { try model.store.delete(capture); libraryError = nil }
                            catch { libraryError = error.localizedDescription }
                        }
                    }
                }
            }
            .navigationTitle("Library")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    NavigationLink("Macs") { MacsScreen() }.accessibilityIdentifier("macs")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink("Settings") { SettingsScreen() }.accessibilityIdentifier("settings")
                }
            }
            .onAppear { model.store.reload() }
            .onChange(of: model.store.captures) {
                if model.opened == nil { model.closeReview() }
            }
        }
    }
}

struct SettingsScreen: View {
    @Environment(AppModel.self) private var model
    @State private var confirming = false
    @State private var pendingDeletion: [StoredCapture] = []
    @State private var deletionError: String?

    var body: some View {
        @Bindable var model = model
        Form {
            Section("Capture") {
                Stepper("Brackets per shot: \(min(model.settings.bracketCount, model.maxBrackets))",
                        value: $model.settings.bracketCount, in: 1...model.maxBrackets)
                Picker("Exposure step", selection: $model.settings.stepEV) {
                    ForEach([1.0, 1.5, 2.0, 3.0], id: \.self) { Text("\($0, specifier: "%g") EV").tag($0) }
                }
                Picker("Merged image width", selection: $model.settings.mergedWidth) {
                    Text("1,024 pixels").tag(1024)
                    Text("2,016 pixels").tag(2016)
                }
                Text("The RAW brackets are always kept at full size beside the merged image.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("Transfer") {
                NavigationLink("Macs") { MacsScreen() }
            }
            Section("Storage") {
                LabeledContent("Captures", value: "\(model.store.captures.count)")
                LabeledContent("Storage used", value: ByteCountFormatter.string(fromByteCount: Int64(model.store.storageBytes), countStyle: .file))
                    .accessibilityIdentifier("storage-used")
                if let deletionError { Text(deletionError).foregroundStyle(.red) }
                Button("Delete All Captures", role: .destructive) {
                    pendingDeletion = model.store.captures
                    confirming = true
                }
                    .disabled(model.store.captures.isEmpty)
                    .accessibilityIdentifier("delete-all")
            }
            Section("This iPhone") {
                CapabilityList(capabilities: model.source.capabilities, isReplay: model.source.isReplay)
            }
        }
        .navigationTitle("Settings")
        .confirmationDialog("Delete every capture on this iPhone? This cannot be undone.", isPresented: $confirming, titleVisibility: .visible) {
            Button("Delete All", role: .destructive) {
                do { try model.store.deleteAll(confirmed: pendingDeletion); deletionError = nil }
                catch { deletionError = error.localizedDescription }
            }
        }
    }
}
