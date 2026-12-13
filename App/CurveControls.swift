import SwiftUI
import StudioKit
import UniformTypeIdentifiers

struct CurveControls: View {
    let document: StudioDocument
    @Environment(\.undoManager) private var undo
    @State private var importing = false
    @State private var curves: LightCurves?
    @State private var filename = ""
    @State private var seconds: Float = 0
    @State private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Light curves").textCase(.uppercase).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Button("Load Curves…", systemImage: "folder") { importing = true }
            if let curves {
                Text(filename).font(.callout).lineLimit(1).truncationMode(.middle)
                LabeledContent("Curve time", value: seconds.formatted(.number.precision(.fractionLength(2))) + " s")
                    .monospacedDigit()
                Slider(value: $seconds, in: 0...curves.previewDuration) { Text("Curve time") }
                    .labelsHidden().controlSize(.small)
                samples(curves)
                Text("Only the sampled gains are saved in this project.").font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Load a .nlightcurves file to preview gains.").font(.caption).foregroundStyle(.secondary)
            }
            if let issue {
                Label(issue, systemImage: "exclamationmark.triangle").font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [UTType(filenameExtension: "nlightcurves") ?? .data]) { result in
            do {
                let url = try result.get()
                let scope = url.startAccessingSecurityScopedResource()
                defer { if scope { url.stopAccessingSecurityScopedResource() } }
                let next = try LightCurves(Data(contentsOf: url, options: .mappedIfSafe))
                _ = try next.values(for: document.project, at: 0)
                filename = url.lastPathComponent
                seconds = 0
                curves = next
                issue = nil
            } catch {
                issue = error.localizedDescription
            }
        }
    }

    @ViewBuilder
    private func samples(_ curves: LightCurves) -> some View {
        let result = Result { try curves.values(for: document.project, at: seconds) }
        switch result {
        case .success(let sampled):
            ForEach(curves.names, id: \.self) { name in
                if let gain = sampled[name] {
                    LabeledContent(name, value: gain.formatted(.number.precision(.fractionLength(3))))
                        .font(.caption.monospacedDigit())
                }
            }
            Button("Apply Gains") {
                do {
                    let next = try curves.applying(to: document.project, at: seconds)
                    document.change(next, undo: undo, name: String(localized: "Apply light curves"))
                    issue = nil
                } catch {
                    issue = error.localizedDescription
                }
            }
        case .failure(let error):
            Label(error.localizedDescription, systemImage: "exclamationmark.triangle").font(.caption)
        }
    }
}
