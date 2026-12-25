import CompanionFormat
import SwiftUI

struct ReviewScreen: View {
    @Environment(AppModel.self) private var model
    @State private var shotID = ""
    @State private var exposureEV = 0.0
    @State private var showFlags = true
    /// Empty samples the gray card. Otherwise the surface class to colour.
    @State private var sampleTarget = ""
    @State private var lastSample = ""

    private func sample(_ shot: ShotSummary, at point: CGPoint) {
        let x = min(shot.radiance.width - 1, max(0, Int(point.x * CGFloat(shot.radiance.width))))
        let y = min(shot.radiance.height - 1, max(0, Int(point.y * CGFloat(shot.radiance.height))))
        guard let mean = RadianceRenderer.mean(shot.radiance, x: x, y: y, radius: 2) else {
            lastSample = "No valid pixels there."
            return
        }
        lastSample = String(format: "Sample %.4g, %.4g, %.4g", mean.x, mean.y, mean.z)
        guard model.opened == nil else { return }
        if sampleTarget.isEmpty { model.setGrayCard(shot: shot.id, rgb: mean) }
        else if let card = model.draft.grayCard, card.shot == shot.id,
                let color = RoomScan.baseColor(sample: mean, card: SIMD3(card.rgb[0], card.rgb[1], card.rgb[2]), reflectance: card.reflectance) {
            model.setBaseColor(color, for: sampleTarget)
        } else { lastSample = "Read the gray card in this shot first." }
    }

    var body: some View {
        let content = model.content
        let shot = content.shots.first { $0.id == shotID } ?? content.shots.first
        NavigationStack {
            Form {
                Section(content.title) {
                    if content.shots.isEmpty {
                        Text("No shots to review yet.").foregroundStyle(.secondary)
                    } else {
                        Picker("Shot", selection: Binding(get: { shot?.id ?? "" }, set: { shotID = $0 })) {
                            ForEach(content.shots) { Text("Shot \($0.id)").tag($0.id) }
                        }
                        .accessibilityIdentifier("shot-picker")
                    }
                    if model.opened != nil {
                        Button("Back to the Capture in Progress") { model.closeReview() }
                    }
                }
                if let shot {
                    Section("Shot \(shot.id)") {
                        ShotPreview(radiance: shot.radiance, exposureEV: exposureEV, showFlags: showFlags) {
                            sample(shot, at: $0)
                        }
                        .id(shot.previewID)
                        .aspectRatio(CGFloat(shot.radiance.width) / CGFloat(shot.radiance.height), contentMode: .fit)
                        VStack(alignment: .leading) {
                            Text("Exposure \(exposureEV, specifier: "%+.1f") EV")
                            Slider(value: $exposureEV, in: -10...10, step: 0.5)
                                .accessibilityIdentifier("exposure")
                        }
                        Toggle("Mark clipped and black pixels", isOn: $showFlags)
                        LabeledContent("Size", value: "\(shot.radiance.width) × \(shot.radiance.height)")
                        LabeledContent("Brackets", value: shot.camera.exposureTimes.map { String(format: "%.4g s", $0) }.joined(separator: ", "))
                        LabeledContent("Lamps on", value: shot.lampsOn.isEmpty ? "none" : shot.lampsOn.joined(separator: ", "))
                            .accessibilityIdentifier("review-lamps")
                        LabeledContent("Camera position", value: shot.camera.hasPose
                            ? String(format: "%.2f, %.2f, %.2f m", shot.camera.pose[12], shot.camera.pose[13], shot.camera.pose[14]) : "not recorded")
                            .accessibilityIdentifier("review-pose")
                        if !shot.linear {
                            Label("Processed format: not linear.", systemImage: "exclamationmark.triangle").font(.footnote)
                        }
                    }
                    Section("Gray card and base colours") {
                        Picker("A tap on the picture samples", selection: $sampleTarget) {
                            Text("Gray card").tag("")
                            ForEach(content.room, id: \.name) { Text($0.name).tag($0.name) }
                        }
                        LabeledContent("Gray card", value: content.grayCard.map {
                            String(format: "%.4g, %.4g, %.4g in shot %@", $0.rgb[0], $0.rgb[1], $0.rgb[2], $0.shot)
                        } ?? "not read")
                            .accessibilityIdentifier("gray-card")
                        if !lastSample.isEmpty { Text(lastSample).font(.footnote).foregroundStyle(.secondary) }
                    }
                    if !content.room.isEmpty || shot.camera.hasPose {
                        Section("Pose in the room") {
                            PlanView(surfaces: content.room, lamps: model.opened == nil ? model.placedLamps : content.lamps,
                                     cameras: [shot.camera])
                        }
                    }
                }
            }
            .navigationTitle("Review")
            .onChange(of: shot?.previewID) { lastSample = "" }
            .onChange(of: model.reviewID) {
                shotID = ""
                sampleTarget = ""
                lastSample = ""
            }
        }
    }
}

/// The parent resets this view for each captured image. Sampling always uses
/// the original linear radiance, even while a new exposure is rendering.
private struct ShotPreview: View {
    let radiance: RadianceImage
    let exposureEV: Double
    let showFlags: Bool
    let sample: (CGPoint) -> Void

    private struct Request: Equatable {
        let ev: Double
        let flags: Bool
    }

    @State private var displayed: (request: Request, image: CGImage)?
    @State private var failed = false

    var body: some View {
        let request = Request(ev: exposureEV, flags: showFlags)
        GeometryReader { area in
            ZStack {
                if let displayed {
                    Image(decorative: displayed.image, scale: 1).resizable().interpolation(.none)
                        .onTapGesture { point in
                            sample(CGPoint(x: point.x / max(1, area.size.width), y: point.y / max(1, area.size.height)))
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Shot preview")
                        .accessibilityValue(Text("Exposure \(displayed.request.ev, specifier: "%+.1f") EV"))
                        .accessibilityIdentifier("review-image")
                        .overlay(alignment: .topTrailing) {
                            if displayed.request != request {
                                ProgressView().controlSize(.small).padding(8)
                                    .background(.regularMaterial, in: Circle())
                                    .padding(8).allowsHitTesting(false)
                            }
                        }
                } else if failed {
                    Text("Could not render this shot.")
                } else {
                    ProgressView()
                }
            }.frame(width: area.size.width, height: area.size.height)
        }
        .task(id: request) {
            guard displayed?.request != request else { return }
            failed = false
            do {
                let image = try await RadianceRenderer.reviewImage(radiance, exposureEV: request.ev, showFlags: request.flags)
                try Task.checkCancellation()
                if let image {
                    displayed = (request, image)
                } else {
                    displayed = nil
                    failed = true
                }
            } catch is CancellationError {
                // A newer exposure or a different shot owns the preview.
            } catch {
                guard !Task.isCancelled else { return }
                displayed = nil
                failed = true
            }
        }
    }
}
