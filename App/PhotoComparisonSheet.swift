import CompanionFormat
import StudioKit
import SwiftUI
import UniformTypeIdentifiers

private enum PhotoSource: Equatable, Sendable {
    case linked(HistoryReference, URL)
    case file(URL)

    func resolve() throws -> URL {
        switch self {
        case .file(let url): url
        case .linked(let reference, let file): try PhotoOptions.resolve(reference, relativeTo: file)
        }
    }

    var label: String {
        switch self {
        case .file(let url): url.lastPathComponent
        case .linked(let reference, _): reference.path
        }
    }

    @concurrent func listShots() async throws -> PhotoOptions.Selection {
        let url = try resolve()
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        switch self {
        case .file: return try PhotoOptions.Selection(capture: url)
        case .linked(let pin, _): return try PhotoOptions.Selection(capture: url, reference: pin)
        }
    }
}

private enum PhotoInput {
    case capture, field, mask, alignment

    var types: [UTType] {
        switch self {
        case .capture: [.lightReferenceCapture, .folder]
        case .field: [UTType(filenameExtension: "nlight") ?? .data]
        case .mask: [.png]
        case .alignment: [.json]
        }
    }
}

private struct PhotoStudy: Sendable {
    let value: PhotoCompare.Result
    let png: Data

    @concurrent static func run(_ project: Project, source: PhotoSource, selection: PhotoOptions.Selection,
                                options: PhotoOptions) async throws -> PhotoStudy {
        let capture = try source.resolve()
        let scoped = [capture, options.field, options.mask, options.alignment]
            .compactMap { $0 }.filter { $0.startAccessingSecurityScopedResource() }
        defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
        let result = try options.compare(project, capture: capture, selection: selection)
        return try PhotoStudy(value: result, png: result.errorImagePNG())
    }

    @concurrent func save(_ output: URL) async throws {
        let scoped = output.startAccessingSecurityScopedResource()
        defer { if scoped { output.stopAccessingSecurityScopedResource() } }
        try value.export(to: output)
    }
}

struct PhotoComparisonSheet: View {
    let document: StudioDocument
    @Environment(\.dismiss) private var dismiss
    @State private var input = PhotoInput.capture
    @State private var choosing = false
    @State private var source: PhotoSource?
    @State private var requestID = 0
    @State private var selection: PhotoOptions.Selection?
    @State private var options = PhotoOptions()
    @State private var loading = false
    @State private var comparing = false
    @State private var saving = false
    @State private var study: PhotoStudy?
    @State private var saved: URL?
    @State private var failure: String?

    private var busy: Bool { loading || comparing || saving }

    private var references: [HistoryReference] {
        document.history?.references.filter { $0.kind == "capture" && $0.path.lowercased().hasSuffix(".lightreference") } ?? []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Compare Reference Photo").font(.title2.bold())
            Text("Match the camera in a Light Reference shot to the current scene. This exploratory fit uses relative light levels and one diffuse bounce.")
                .fixedSize(horizontal: false, vertical: true).foregroundStyle(.secondary)
            inputs.disabled(busy)
            Divider()
            if let study {
                PhotoResults(study: study)
            } else if loading {
                ProgressView("Checking capture files…").frame(maxWidth: .infinity)
            } else if comparing {
                ProgressView("Rendering and fitting light layers…").frame(maxWidth: .infinity)
            }
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            actions
        }
        .padding(22).frame(width: 660)
        .interactiveDismissDisabled(saving)
        .onAppear {
            if let file = document.configuration?.fileURL, references.count == 1, let link = references.first {
                select(.linked(link, file))
            }
        }
        .onChange(of: options) { clear() }
        .onChange(of: document.project) { comparing = false; clear() }
        .fileImporter(isPresented: $choosing, allowedContentTypes: input.types) { result in
            do {
                let url = try result.get()
                switch input {
                case .capture: select(.file(url))
                case .mask: options.mask = url
                case .alignment: options.alignment = url
                case .field: options.field = url
                }
            } catch where (error as NSError).code == NSUserCancelledError {}
            catch { failure = error.localizedDescription }
        }
        .fileDialogDefaultDirectory(input == .capture ? PhoneInbox.inbox : nil)
        .task(id: requestID) { await checkSource() }
        .task(id: comparing) {
            guard comparing, let source, let selection else { return }
            do {
                let next = try await PhotoStudy.run(document.project, source: source, selection: selection, options: options)
                try Task.checkCancellation()
                study = next
            } catch {
                guard !Task.isCancelled else { return }
                failure = error.localizedDescription
            }
            comparing = false
        }
    }

    @ViewBuilder private var inputs: some View {
        HStack {
            Button("Choose Capture…", systemImage: "folder") { choose(.capture) }
            if let file = document.configuration?.fileURL, !references.isEmpty {
                Menu("Project Captures") {
                    ForEach(references, id: \.role) { link in
                        Button(link.path) { select(.linked(link, file)) }
                    }
                }.fixedSize()
            }
            if let source {
                Text(verbatim: source.label).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            }
        }
        HStack(spacing: 18) {
            if let shots = selection?.shots, !shots.isEmpty {
                Picker("Shot", selection: $options.shot) {
                    ForEach(shots, id: \.self) { name in Text(verbatim: name).tag(Optional(name)) }
                }.fixedSize()
            }
            Picker("Maximum width", selection: $options.width) {
                ForEach([32, 64, 128, 192, 256, 384], id: \.self) { width in
                    Text("\(width) px").tag(width)
                }
            }.fixedSize()
            Toggle("Direct light", isOn: $options.direct)
        }
        DisclosureGroup("Field, matte and alignment") {
            VStack(alignment: .leading, spacing: 7) {
                fileOption("Neural field…", .field, $options.field, "CPU reference")
                fileOption("PNG mask…", .mask, $options.mask, "All valid surfaces")
                fileOption("Align points…", .alignment, $options.alignment, "Shared coordinates")
            }.padding(.top, 6)
        }
    }

    private func fileOption(_ title: LocalizedStringKey, _ type: PhotoInput, _ url: Binding<URL?>,
                            _ fallback: LocalizedStringKey) -> some View {
        HStack {
            Button(title) { choose(type) }.frame(minWidth: 124, alignment: .leading)
            if let path = url.wrappedValue {
                Text(verbatim: path.lastPathComponent).lineLimit(1).truncationMode(.middle)
                Button("Remove", systemImage: "xmark.circle") { url.wrappedValue = nil }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
            } else { Text(fallback).foregroundStyle(.secondary) }
        }
    }

    private var actions: some View {
        HStack {
            if let study {
                Button("Save Comparison…") { export(study) }.disabled(saving)
                if saving { ProgressView().controlSize(.small) }
                if let saved {
                    Button(saved.lastPathComponent) { NSWorkspace.shared.activateFileViewerSelecting([saved]) }
                        .buttonStyle(.link).lineLimit(1).truncationMode(.middle)
                }
            }
            Spacer()
            Button("Done") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
            if comparing {
                Button("Cancel Comparison") { comparing = false }
            } else {
                Button("Compare") { clear(); comparing = true }
                    .keyboardShortcut(.defaultAction).disabled(busy || options.shot == nil || source == nil || selection == nil)
            }
        }
    }

    private func clear() {
        study = nil
        saved = nil
        failure = nil
    }

    private func choose(_ type: PhotoInput) {
        input = type
        choosing = true
    }

    private func select(_ capture: PhotoSource) {
        // Reselecting the same path should re-read a repaired or replaced bundle.
        clear()
        selection = nil
        options.shot = nil
        loading = true
        source = capture
        requestID += 1
    }

    private func checkSource() async {
        guard let source else { loading = false; return }
        let request = requestID
        do {
            let listed = try await source.listShots()
            guard !Task.isCancelled, requestID == request else { return }
            selection = listed
            options.shot = listed.shots.first
        } catch {
            guard !Task.isCancelled, requestID == request else { return }
            failure = error.localizedDescription
        }
        loading = false
    }

    private func export(_ study: PhotoStudy) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Photo comparison"
        panel.message = String(localized: "Choose a new folder for the report, fitted render and error images.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                try await study.save(url)
                saved = url
                failure = nil
            } catch { failure = error.localizedDescription }
        }
    }
}

private struct PhotoResults: View {
    let study: PhotoStudy
    private var report: PhotoComparison { study.value.report }

    var body: some View {
        HStack(alignment: .top, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                if let image = NSImage(data: study.png) {
                    Image(nsImage: image).resizable().interpolation(.none).scaledToFit()
                        .frame(width: 230, height: 156)
                        .accessibilityLabel("Photo error map")
                }
                Text("Red means a brighter photo, blue a darker photo. White matches, grey is excluded. Full colour marks two stops.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.frame(width: 230)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if let check = report.calibration {
                        if check.passed {
                            Label("Synthetic check passed", systemImage: "checkmark.circle")
                        } else {
                            Label("Synthetic check outside limits", systemImage: "exclamationmark.triangle")
                        }
                        LabeledContent("Largest scale error",
                                       value: check.maximumRelativeScaleError.formatted(.percent.precision(.fractionLength(3))))
                        Text("Target below 1% scale error and 0.05 stops median error. Applies only to the synthetic lamps.")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Divider()
                    }
                    LabeledContent("Median error (stops)", value: report.medianAbsLog2Error.formatted(.number.precision(.fractionLength(3))))
                    LabeledContent("Within one stop", value: report.shareWithinOneStop.formatted(.percent.precision(.fractionLength(1))))
                    LabeledContent("Fitted pixels", value: report.pixels.formatted())
                    LabeledContent("Excluded pixels", value: (report.width * report.height - report.pixels).formatted())
                    Text("\(report.width) × \(report.height) · \(report.indirectSource)")
                        .font(.callout).foregroundStyle(.secondary)
                    Divider()
                    Text("Fitted layer scales").font(.headline)
                    ForEach(report.layers, id: \.id) { layer in
                        LabeledContent {
                            if let scale = layer.scale { Text(scale.formatted(.number.precision(.significantDigits(1...4)))) }
                            else if layer.lit { Text("Too faint") }
                            else { Text("Off") }
                        } label: { Text(verbatim: layer.name) }
                        if let check = report.calibration, let target = check.expectedScales[layer.id],
                           let error = check.relativeScaleErrors[layer.id] {
                            HStack {
                                Text("Expected")
                                Text(target.formatted(.number.precision(.significantDigits(1...5))))
                                Spacer()
                                Text("Error")
                                Text(error.formatted(.percent.precision(.fractionLength(3))))
                            }.font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if !report.warnings.isEmpty {
                        Label(report.warnings.joined(separator: "\n"), systemImage: "exclamationmark.triangle")
                            .font(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .monospacedDigit().textSelection(.enabled)
            }.frame(height: 220)
        }
    }
}
