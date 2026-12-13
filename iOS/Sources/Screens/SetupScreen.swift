import AVFoundation
import SwiftUI

/// The live camera layer, or the replay frame, with the clipped-pixel overlay on top.
struct PreviewPane: View {
    @Environment(AppModel.self) private var model
    var showOverlay = true
    var onTap: ((CGPoint) -> Void)?

    var body: some View {
        let preview = model.source.preview
        GeometryReader { area in
            ZStack {
                Color.black
                if let session = model.source.captureSession {
                    CameraLayerView(session: session)
                } else if let image = preview.image {
                    Image(decorative: image, scale: 1).resizable().interpolation(.none)
                }
                if showOverlay, let overlay = preview.overlay {
                    Image(decorative: overlay, scale: 1).resizable().interpolation(.none).opacity(0.7)
                        .accessibilityIdentifier("clipped-overlay")
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { point in
                onTap?(CGPoint(x: point.x / max(1, area.size.width), y: point.y / max(1, area.size.height)))
            }
        }
        .aspectRatio(4.0 / 3.0, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityIdentifier("preview")
    }
}

struct CameraLayerView: UIViewRepresentable {
    let session: AVCaptureSession

    final class LayerView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    }

    func makeUIView(context: Context) -> LayerView {
        let view = LayerView()
        if let layer = view.layer as? AVCaptureVideoPreviewLayer {
            layer.session = session
            layer.videoGravity = .resizeAspect
        }
        return view
    }

    func updateUIView(_ view: LayerView, context: Context) {}
}

struct SetupScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        let preview = model.source.preview
        NavigationStack {
            Form {
                Section("Brackets") {
                    Stepper("Brackets per shot: \(min(model.settings.bracketCount, model.maxBrackets))",
                            value: $model.settings.bracketCount, in: 1...model.maxBrackets)
                        .accessibilityIdentifier("bracket-count")
                    Picker("Exposure step", selection: $model.settings.stepEV) {
                        ForEach([1.0, 1.5, 2.0, 3.0], id: \.self) { Text("\($0, specifier: "%g") EV").tag($0) }
                    }
                    if !model.source.capabilities.raw && !model.source.isReplay {
                        Label("This camera gives no RAW brackets. Shots use a processed format and are not linear.",
                              systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                    }
                }
                Section("Focus and white balance") {
                    PreviewPane(showOverlay: false) { point in
                        Task {
                            do { try await model.source.lock(at: point) }
                            catch { model.message = error.localizedDescription }
                        }
                    }
                    LabeledContent("Focus and white balance", value: preview.locked ? "locked" : "tap the picture to lock")
                        .accessibilityIdentifier("lock-state")
                }
                Section("Tripod") {
                    LabeledContent("Level", value: String(format: "%.1f° off", preview.tiltDegrees))
                        .accessibilityIdentifier("level")
                    Label(preview.steady ? "Tripod steady" : "Moving: wait or use a tripod",
                          systemImage: preview.steady ? "checkmark.circle" : "hand.raised")
                        .accessibilityIdentifier("steady")
                }
                Section {
                    Text(preview.status).font(.footnote).foregroundStyle(.secondary)
                        .accessibilityIdentifier("source-status")
                    MessageLine()
                }
            }
            .navigationTitle("Setup")
        }
    }
}
