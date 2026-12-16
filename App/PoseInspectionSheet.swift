import SwiftUI
import StudioKit
import UniformTypeIdentifiers

/// Keep the pose fixed for the entire comparison, including report export.
struct PoseInspectionSheet: View {
    let bake: GeometryBake
    let weights: [Float]
    let method: PoseInspection.Method
    @Environment(\.dismiss) private var dismiss
    @State private var result: PoseInspection?
    @State private var failure: String?
    @State private var job: Task<Void, Never>?
    @State private var saved: URL?

    private var poseName: String {
        let labels = zip(bake.endpointNames, weights).compactMap { name, weight in
            weight > 0 ? name + " " + weight.formatted(.percent.precision(.fractionLength(0...1))) : nil
        }
        return labels.isEmpty ? String(localized: "Base pose") : labels.joined(separator: "  ·  ")
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Pose inspection", systemImage: "scope").font(.headline)
                Spacer()
                Text(verbatim: poseName).lineLimit(1).help(poseName).foregroundStyle(.secondary)
            }.padding(16)
            Divider()
            if let result {
                PoseResults(inspection: result, method: method).padding(16)
            } else if failure == nil {
                Spacer()
                ProgressView("Tracing held-out receivers…")
                Spacer()
            } else {
                ContentUnavailableView("Pose comparison unavailable", systemImage: "exclamationmark.triangle")
            }
            Divider()
            HStack {
                if let result {
                    if let device = result.report.metalDevice {
                        let peak = result.report.peakMetalDifference
                        if result.report.passesMetalCheck == true {
                            Label("Metal check passed", systemImage: "checkmark.circle")
                        } else {
                            Label("Metal mismatch", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        }
                        Text(verbatim: device + " · ΔRGB " + number(peak.map(Double.init))).monospacedDigit()
                    } else {
                        Button("Check Metal") { run(result, output: nil) }.disabled(job != nil)
                    }
                }
                if job != nil { ProgressView().controlSize(.small) }
                if let failure {
                    Text(verbatim: failure).foregroundStyle(.orange).lineLimit(2).help(failure)
                } else if let saved {
                    Button("Show export") { NSWorkspace.shared.activateFileViewerSelecting([saved]) }
                }
                Spacer()
                if let result {
                    Button("Save pose report…") { save(result) }.disabled(job != nil)
                }
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(16)
        }
        .frame(width: 860, height: 576)
        .task {
            do {
                let value = try await Self.inspect(bake, weights: weights)
                try Task.checkCancellation()
                result = value
            } catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }
        .onDisappear { job?.cancel() }
    }

    @concurrent private static func inspect(_ bake: GeometryBake, weights: [Float]) async throws -> PoseInspection {
        try bake.inspectPose(weights: weights)
    }

    private func save(_ value: PoseInspection) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Pose.json"
        panel.allowedContentTypes = [.json]
        panel.message = String(localized: "Choose a new JSON file for every receiver and method.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        run(value, output: url)
    }

    private func run(_ value: PoseInspection, output: URL?) {
        saved = nil
        failure = nil
        job = Task {
            let work = Task.detached(priority: .userInitiated) {
                var next = value
                if let output { try next.export(to: output) }
                else { try next.verifyMetal() }
                return next
            }
            do {
                let next = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                try Task.checkCancellation()
                result = next
                saved = output
            } catch { if !Task.isCancelled { failure = error.localizedDescription } }
            job = nil
        }
    }
}

private func number(_ value: Double?) -> String {
    guard let value else { return "—" }
    if value != 0 && abs(value) < 0.001 { return String(format: "%.2g", value) }
    return value.formatted(.number.precision(.significantDigits(1...4)))
}

private struct PoseView: Hashable {
    var method: PoseInspection.Method
    var scope: PoseInspection.Scope = .all
    var display: PoseInspection.Display = .error
}

struct PoseResults: View {
    let inspection: PoseInspection
    @State private var selection: PoseView
    @State private var frame: PoseInspection.Frame?
    @State private var focus: Int?
    @State private var revision = 0
    private static let initialCamera = Camera(yaw: 0.59, pitch: 0.25, zoom: 0.89)
    @State private var camera = initialCamera
    @State private var start: Camera?
    @State private var failure: String?

    init(inspection: PoseInspection, method: PoseInspection.Method) {
        self.inspection = inspection
        _selection = State(initialValue: PoseView(method: method))
    }

    private var stats: PoseInspection.Metrics? {
        inspection.report.methods.first { $0.method == selection.method }?.metrics(selection.scope)
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Picker("Decoder", selection: $selection.method) {
                    Text("Ordered").tag(PoseInspection.Method.ordered)
                    Text("Latent").tag(PoseInspection.Method.latent)
                    if inspection.report.methods.contains(where: { $0.method == .corrected }) {
                        Text("Corrected").tag(PoseInspection.Method.corrected)
                    }
                }.pickerStyle(.segmented).fixedSize()
                Spacer()
                Picker("Receivers", selection: $selection.scope) {
                    Text("All held-out").tag(PoseInspection.Scope.all)
                    Text("Blocked paths").tag(PoseInspection.Scope.blocked)
                    Text("Overlapping patches").tag(PoseInspection.Scope.overlap)
                    Text("Worse than ordered").tag(PoseInspection.Scope.worse)
                        .disabled(selection.method == .ordered)
                }.fixedSize()
            }
            HStack(spacing: 16) {
                VStack(spacing: 9) {
                    stage
                    Picker("Display", selection: $selection.display) {
                        Text("RGB error").tag(PoseInspection.Display.error)
                        Text("CPU reference").tag(PoseInspection.Display.reference)
                        Text("Decoded").tag(PoseInspection.Display.decoded)
                    }.pickerStyle(.segmented).labelsHidden()
                    if selection.display == .error {
                        HStack {
                            Label("Too bright", systemImage: "plus.circle.fill").foregroundStyle(.orange)
                            Label("Too dark", systemImage: "minus.circle.fill").foregroundStyle(.blue)
                            Spacer()
                            Text(verbatim: "P95 ΔRGB " + number(Double(inspection.report.errorScaleRGB)))
                        }.font(.caption)
                    } else {
                        Text("Grey surfaces are outside the selection.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Divider()
                details.frame(width: 288)
            }
        }
        .onChange(of: selection.method) {
            if selection.method == .ordered && selection.scope == .worse { selection.scope = .all }
        }
        .task(id: selection) {
            let options = selection
            failure = nil
            do {
                let next = try await Self.draw(inspection, options)
                try Task.checkCancellation()
                frame = next
                revision += 1
                if !next.ranked.contains(where: { $0.id == focus }) {
                    await Task.yield()
                    try Task.checkCancellation()
                    focus = next.ranked.first?.id
                }
            } catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }
    }

    @concurrent private static func draw(_ inspection: PoseInspection, _ options: PoseView) async throws -> PoseInspection.Frame {
        try inspection.frame(method: options.method, scope: options.scope, display: options.display)
    }

    private var selected: PoseInspection.Receiver? {
        guard let focus else { return nil }
        return frame?.ranked.first { $0.id == focus }
    }

    private var stage: some View {
        ZStack {
            Color.black
            if let failure {
                Text(verbatim: failure).foregroundStyle(.white).padding()
            } else if let frame {
                Viewport(mesh: frame.mesh, revision: revision, camera: camera, unlit: true) { failure = $0 }
                    .accessibilityLabel("Held-out receiver map")
                    .gesture(DragGesture().onChanged { event in
                        let anchor = start ?? camera
                        start = anchor
                        camera.yaw = anchor.yaw + event.translation.width * 0.008
                        camera.pitch = min(1.55, max(-1.55, anchor.pitch + event.translation.height * 0.008))
                    }.onEnded { _ in start = nil })
                    .onTapGesture(count: 2) { camera = Self.initialCamera }
                if let selected {
                    GeometryReader { proxy in
                        Circle().stroke(.black, lineWidth: 5)
                            .overlay(Circle().stroke(.white, lineWidth: 2))
                            .frame(width: 16, height: 16)
                            .position(position(inspection.viewPosition(selected), size: proxy.size))
                    }.allowsHitTesting(false)
                }
            } else { ProgressView() }
        }.clipShape(RoundedRectangle(cornerRadius: 10))
    }

    /// Match sceneVertex. Draw this locator through occluders so the user can
    /// orbit to a sample even when the current pose blocks the line of sight.
    private func position(_ p: SIMD3<Float>, size: CGSize) -> CGPoint {
        let x = Double(p.x), y = Double(p.y), z = Double(p.z)
        let u = cos(camera.yaw) * x + sin(camera.yaw) * z
        let depth = -sin(camera.yaw) * x + cos(camera.yaw) * z
        let v = cos(camera.pitch) * y - sin(camera.pitch) * depth
        let w = 1 - 0.105 * (sin(camera.pitch) * y + cos(camera.pitch) * depth)
        let scale = min(0.78 * size.height, 0.61 * size.width) * camera.zoom / (2 * w)
        return CGPoint(x: size.width / 2 + u * scale, y: size.height / 2 - v * scale)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 8) {
            metric("Receivers", (stats?.count ?? 0).formatted())
            metric("Relative MSE", number(stats?.relativeMSE))
            metric("Mean excess Y", number(stats?.meanExcessY))
            metric("Worse than ordered", (stats?.worseThanOrdered ?? 0).formatted())
            Divider()
            if let frame, !frame.ranked.isEmpty {
                Table(frame.ranked, selection: $focus) {
                    TableColumn("Receiver") { row in
                        Text(verbatim: "#\(row.id)")
                    }.width(min: 64, ideal: 78)
                    TableColumn("ΔRGB") { row in
                        Text(verbatim: number(row.error(selection.method).map(Double.init)))
                    }.width(min: 68, ideal: 78)
                    TableColumn("ΔY") { row in
                        Text(verbatim: number(row.luminanceDelta(selection.method).map(Double.init)))
                    }.width(min: 70, ideal: 78)
                }
            } else {
                Text("No matching receivers").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let selected {
                let point = selected.positionMeters
                metric("Mesh node", selected.node.formatted())
                metric("Position (m)", [point.x, point.y, point.z].map { number(Double($0)) }.joined(separator: ", "))
                metric("Blocked weight", selected.blockedWeight.formatted(.percent.precision(.fractionLength(1))))
                metric("Active patches", selected.activeRows.count.formatted())
            }
        }.font(.callout.monospacedDigit())
    }

    private func metric(_ title: LocalizedStringKey, _ value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(verbatim: value)
        }
    }
}
