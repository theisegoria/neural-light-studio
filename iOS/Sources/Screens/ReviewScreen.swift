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
                        GeometryReader { area in
                            if let image = RadianceRenderer.image(shot.radiance, exposureEV: exposureEV, showFlags: showFlags) {
                                Image(decorative: image, scale: 1).resizable().interpolation(.none)
                                    .onTapGesture { point in
                                        sample(shot, at: CGPoint(x: point.x / max(1, area.size.width), y: point.y / max(1, area.size.height)))
                                    }
                            }
                        }
                        .aspectRatio(CGFloat(shot.radiance.width) / CGFloat(shot.radiance.height), contentMode: .fit)
                        .accessibilityIdentifier("review-image")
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
            .onChange(of: model.reviewID) {
                shotID = ""
                sampleTarget = ""
                lastSample = ""
            }
        }
    }
}
