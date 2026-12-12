import SwiftUI
import StudioKit
import UniformTypeIdentifiers

private struct Request: Equatable {
    var project: Project
    var mode: Int
    var time: Double
}

struct Editor: View {
    let document: StudioDocument
    @Environment(\.undoManager) private var undo
    @State private var mode = 0
    @State private var preview: StudioKit.Preview?
    @State private var revision = 0
    @State private var time = 0.25
    @State private var playing = false
    @State private var camera = Camera()
    @State private var dragStart: Camera?
    @State private var inspector = true
    @State private var importing = false
    @State private var failure: String?
    @State private var rendererFailure: String?
    @State private var output: URL?
    @State private var exporting = false
    @State private var busy = false
    @AppStorage("metrics") private var showMetrics = true
    @AppStorage("hints") private var hints = true

    private var request: Request { Request(project: document.project, mode: mode, time: time) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: Studio.symbol).foregroundStyle(Color.studio).font(.title2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(document.project.name).font(.headline).lineLimit(1)
                    Text(document.project.inputName ?? Workspace.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Picker("Display", selection: $mode) {
                    ForEach(Engine.modes, id: \.self) { title in
                        Text(title).tag(Engine.modes.firstIndex(of: title) ?? 0)
                    }
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
            }.padding(.horizontal, 18).padding(.vertical, 12)
            Divider()
            stage
            if let preview, !preview.curves.isEmpty {
                Signals(data: preview.curves, labels: preview.labels, time: $time)
                    .frame(height: 106).padding(.horizontal, 16).padding(.vertical, 10)
                Divider()
            }
            statusBar
        }
        .inspector(isPresented: $inspector) {
            Controls(document: document)
                .inspectorColumnWidth(min: 245, ideal: 285, max: 380)
        }
        .toolbar {
            if !Engine.inputExtensions.isEmpty {
                Button("Import", systemImage: "square.and.arrow.down") { importing = true }
                    .help("Import " + Engine.inputExtensions.joined(separator: ", "))
                    .keyboardShortcut("i", modifiers: [.command, .shift])
            }
            Button("Reset Camera", systemImage: "viewfinder") { camera = Camera() }
                .keyboardShortcut("0", modifiers: .command)
            Button("Export", systemImage: "square.and.arrow.up", action: save)
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(exporting || failure != nil || preview == nil)
            Button("Inspector", systemImage: "sidebar.right") { inspector.toggle() }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: Engine.inputExtensions.map { UTType(filenameExtension: $0) ?? .data }) { result in
            do {
                let url = try result.get()
                Task { await load(url) }
            } catch { failure = error.localizedDescription }
        }
        .task(id: request) { await refresh(request) }
        .task(id: playing) {
            guard playing else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(40)) } catch { return }
                if !busy { time = (time + 0.01).truncatingRemainder(dividingBy: 1) }
            }
        }
        .tint(Color.studio)
    }

    private var stage: some View {
        ZStack {
            Color(white: 0.10)
            if let preview {
                Viewport(mesh: preview.mesh, revision: revision, camera: camera) { rendererFailure = $0 }
                    .accessibilityLabel("\(document.project.name), \(Engine.modes[mode])")
                    .gesture(DragGesture().onChanged { value in
                        let start = dragStart ?? camera
                        dragStart = start
                        camera.yaw = start.yaw + value.translation.width * 0.008
                        camera.pitch = max(-1.55, min(1.55, start.pitch + value.translation.height * 0.008))
                    }.onEnded { _ in dragStart = nil })
                    .onTapGesture(count: 2) { camera = Camera() }
            }
            if let issue = rendererFailure ?? failure {
                ContentUnavailableView("Preview unavailable", systemImage: "exclamationmark.triangle", description: Text(issue))
                    .preferredColorScheme(.dark)
            } else if preview == nil { ProgressView().controlSize(.large) }
        }
        .overlay(alignment: .topLeading) {
            if showMetrics, let preview, failure == nil {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(preview.metrics, id: \.0) { pair in
                        HStack(spacing: 12) {
                            Text(pair.0).foregroundStyle(.white.opacity(0.68))
                            Text(pair.1).monospacedDigit().foregroundStyle(.white)
                        }
                    }
                }
                .font(.caption).padding(12)
                .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 10)).padding(14).allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottomLeading) {
            if hints, preview != nil, failure == nil {
                Text("Drag to orbit  ·  Double-click to reset").font(.caption)
                    .foregroundStyle(.white.opacity(0.65)).padding(14).allowsHitTesting(false)
            }
        }
    }

    private var statusBar: some View {
        HStack(spacing: 12) {
            if Workspace.animated {
                Button(playing ? "Pause" : "Play", systemImage: playing ? "pause.fill" : "play.fill") { playing.toggle() }
                    .labelStyle(.iconOnly).keyboardShortcut(.space, modifiers: [])
                Slider(value: $time, in: 0...1) { Text("Playback") }.frame(maxWidth: 220)
                Text(time, format: .percent.precision(.fractionLength(0))).monospacedDigit()
            }
            if busy || exporting { ProgressView().controlSize(.small) }
            if exporting { Text("Exporting…") }
            else if let output {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([output]) }
            }
            Spacer()
            Image(systemName: "magnifyingglass")
            Slider(value: $camera.zoom, in: 0.35...3) { Text("Zoom") }.frame(width: 110)
            Text(camera.zoom, format: .percent.precision(.fractionLength(0))).monospacedDigit().frame(width: 42)
        }.font(.callout).controlSize(.small).padding(.horizontal, 16).frame(height: 42)
    }

    private func refresh(_ input: Request) async {
        busy = true
        do {
            if !playing { try await Task.sleep(for: .milliseconds(65)) }
            let job = Task.detached(priority: .userInitiated) { try Engine.preview(input.project, mode: input.mode, time: input.time) }
            let result = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
            try Task.checkCancellation()
            preview = result
            revision += 1
            failure = nil
        } catch {
            guard !Task.isCancelled else { return }
            failure = error.localizedDescription
            preview = nil
            playing = false
        }
        busy = false
    }

    private func load(_ url: URL) async {
        do {
            let data = try await Task.detached {
                let scope = url.startAccessingSecurityScopedResource()
                defer { if scope { url.stopAccessingSecurityScopedResource() } }
                return try Data(contentsOf: url)
            }.value
            var next = document.project
            next.input = data
            next.inputName = url.lastPathComponent
            next.name = url.deletingPathExtension().lastPathComponent
            document.change(next, undo: undo, name: "Import")
        } catch { NSAlert(error: error).runModal() }
    }

    private func save() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = document.project.name + "." + Engine.outputExtension
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let source = document.project
        exporting = true
        Task {
            defer { exporting = false }
            do {
                try await Task.detached(priority: .userInitiated) { try Engine.export(source, to: url) }.value
                output = url
            } catch { NSAlert(error: error).runModal() }
        }
    }
}
