import CompanionFormat
import SwiftUI
import UIKit

private struct CaptureShareSheet: UIViewControllerRepresentable {
    let package: PreparedCaptureShare

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [package.url], applicationActivities: nil)
        // A chosen activity can outlive the sheet. UIKit releases its completion
        // handler after completion or dismissal, including cancellation.
        controller.completionWithItemsHandler = { [package] _, _, _, _ in
            withExtendedLifetime(package) {}
        }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

struct LibraryScreen: View {
    @Environment(AppModel.self) private var model
    @State private var libraryError: String?
    @State private var preparing: StoredCapture?
    @State private var share: PreparedCaptureShare?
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
                            if model.opening?.capture == capture {
                                ProgressView().accessibilityLabel("Opening capture")
                                Button("Cancel") { model.cancelOpening() }
                                    .accessibilityLabel("Cancel opening capture")
                            } else {
                                Button("Review") {
                                    libraryError = nil
                                    model.requestReview(capture)
                                }
                                .disabled(preparing != nil)
                                .accessibilityIdentifier("review-" + capture.id)
                            }
                            Spacer()
                            if preparing == capture {
                                ProgressView().accessibilityLabel("Preparing capture")
                                Button("Cancel") { preparing = nil }
                            } else {
                                Button("Share") {
                                    libraryError = nil
                                    preparing = capture
                                }
                                .disabled(preparing != nil || model.opening != nil)
                                .accessibilityIdentifier("send-" + capture.id)
                            }
                        }
                        .buttonStyle(.bordered)
                        NavigationLink("Send to Mac") { MacsScreen(capture: capture) }
                            .accessibilityIdentifier("local-send-" + capture.id)
                    }
                    .accessibilityIdentifier("capture-row")
                    .swipeActions {
                        Button("Delete", role: .destructive) {
                            Task {
                                do { try await model.store.delete(capture); libraryError = nil }
                                catch { libraryError = error.localizedDescription }
                            }
                        }
                    }
                }
            }
            .disabled(model.store.deleting)
            .overlay { if model.store.deleting { ProgressView("Checking files…").padding().background(.regularMaterial, in: .rect(cornerRadius: 12)) } }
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
            .onDisappear {
                preparing = nil
                model.cancelOpening()
            }
            .task(id: model.opening?.id) { [request = model.opening] in
                guard let request else { return }
                do {
                    if try await model.open(request) { showReview() }
                } catch {
                    libraryError = error.localizedDescription
                }
            }
            .task(id: preparing) {
                guard let capture = preparing else { return }
                do {
                    let package = try await capture.prepareShare()
                    guard !Task.isCancelled, preparing == capture else { return }
                    try model.store.checkCurrent(capture)
                    share = package
                } catch {
                    guard !Task.isCancelled, preparing == capture else { return }
                    libraryError = error.localizedDescription
                }
                preparing = nil
            }
            .sheet(item: $share) { CaptureShareSheet(package: $0) }
            .onChange(of: model.store.captures) {
                if let request = model.opening {
                    if !model.store.captures.contains(request.capture) { model.cancelOpening() }
                } else if model.opened == nil {
                    model.closeReview()
                }
                if let preparing, !model.store.captures.contains(preparing) { self.preparing = nil }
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
                if model.store.deleting { ProgressView("Checking files…") }
                if let deletionError { Text(deletionError).foregroundStyle(.red) }
                Button("Delete All Captures", role: .destructive) {
                    pendingDeletion = model.store.captures
                    confirming = true
                }
                    .disabled(model.store.captures.isEmpty || model.store.deleting)
                    .accessibilityIdentifier("delete-all")
            }
            Section("This iPhone") {
                CapabilityList(capabilities: model.source.capabilities, isReplay: model.source.isReplay)
            }
        }
        .navigationTitle("Settings")
        .confirmationDialog("Delete every capture on this iPhone? This cannot be undone.", isPresented: $confirming, titleVisibility: .visible) {
            Button("Delete All", role: .destructive) {
                let selection = pendingDeletion
                Task {
                    do { try await model.store.deleteAll(confirmed: selection); deletionError = nil }
                    catch { deletionError = error.localizedDescription }
                }
            }
        }
    }
}
