import CompanionFixtures
import CompanionFormat
import Foundation
import Testing
@testable import LightReference

@MainActor private func replayModel() throws -> (AppModel, ReplaySource) {
    let url = try #require(ReplaySource.fixtureURL(), "The fixture is not in the app bundle.")
    let bundle = try CaptureBundle(url: url)
    let source = try ReplaySource(bundle: bundle)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("unit-" + UUID().uuidString, isDirectory: true)
    let model = AppModel(source: source, store: CaptureStore(root: root))
    model.lamps = source.recordedLamps().map { LampEntry(name: $0.name, position: $0.position, color: $0.color) }
    return (model, source)
}

@MainActor @Test func theAppBundleCarriesTheGeneratedFixture() throws {
    let url = try #require(ReplaySource.fixtureURL())
    let bundle = try CaptureBundle(url: url)
    for file in try SyntheticLightReference.files() { #expect(try bundle.data(file.path) == file.data) }
}

@MainActor @Test func replayedBracketsMergeToTheKnownRadiance() async throws {
    let (model, source) = try replayModel()
    await source.start()
    #expect(source.preview.image != nil && source.preview.overlay != nil && source.preview.steady)
    #expect(source.preview.clippedFraction > 0)
    let input = try await source.shoot(BracketPlan(count: 3, stepEV: 2, mergedWidth: 1024))
    #expect(input.brackets.count == 3 && input.linear)
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("shot-" + UUID().uuidString)
    let output = try ShotPipeline.assemble(input, shot: "01", into: folder)
    let known = try SyntheticLightReference.knownRadiance()
    for y in 0..<known.height {
        for x in 0..<known.width {
            #expect(output.radiance.flag(x, y) == known.flag(x, y))
            guard known.flag(x, y) == RadianceImage.Flag.valid else { continue }
            let truth = SyntheticLightReference.radiance(x, y), value = output.radiance.rgb(x, y)
            #expect(abs(value.x - truth.x) < 0.01 * truth.x)
        }
    }
    #expect(output.entries.map(\.role) == ["raw", "raw", "raw", "hdr", "camera"])
    #expect(output.camera.exposureTimes == SyntheticLightReference.exposureTimes && output.camera.poseSource == "replay")
    #expect(model.maxBrackets == 3)
}

@MainActor @Test func aReplayedCaptureSavesAsAValidBundleWithRoomAndLamps() async throws {
    let (model, _) = try replayModel()
    model.lamps[1].isOn = false
    await model.shoot()
    model.lamps[1].isOn = true
    await model.shoot()
    await model.scanRoom()
    #expect(model.draft.shots.map(\.id) == ["01", "02"])
    #expect(model.draft.room.map(\.name) == ["ceiling", "floor", "table", "wall", "wall-green", "wall-red"])
    let card = try #require(RadianceRenderer.mean(model.draft.shots[0].radiance, x: 30, y: 20, radius: 2))
    model.setGrayCard(shot: "01", rgb: card)
    model.setBaseColor(try #require(RoomScan.baseColor(sample: card * 2, card: card)), for: "wall")
    model.notes = "  replay test  "
    model.saveCapture(now: Date(timeIntervalSince1970: 1_797_206_400))
    #expect(model.draft.shots.isEmpty, "saving clears the draft: \(model.message ?? "")")
    let stored = try #require(model.store.captures.first)
    let bundle = try CaptureBundle(url: stored.url)
    let studio = bundle.manifest.studio
    #expect(studio.units == "relative" && studio.linear == true && studio.notes == "replay test")
    #expect(studio.lampsOn == ["01": ["Warm lamp"], "02": ["Warm lamp", "Cool lamp"]])
    #expect(studio.grayCard?.shot == "01")
    #expect(abs((studio.surfaceColors?["wall"]?[0] ?? 0) - 0.36) < 1e-5)
    #expect(bundle.manifest.device.model == "Replay" && bundle.manifest.clock.source == "replay")
    #expect(bundle.manifest.files(role: "raw").count == 6)
    #expect(try RoomGLTF.readLamps(bundle.data("lights.gltf")).map(\.name) == ["Warm lamp", "Cool lamp"])
    #expect(try RoomGLTF.readRoom(bundle.data("room.gltf")).reduce(0) { $0 + $1.triangleCount } == 30)
    let reviewed = try CaptureContent(bundle: bundle, title: "saved")
    #expect(reviewed.shots.count == 2 && reviewed.room.count == 6 && reviewed.lamps.count == 2)
    #expect(model.store.storageBytes == bundle.totalBytes)
    model.store.deleteAll()
    #expect(model.store.captures.isEmpty && !FileManager.default.fileExists(atPath: stored.url.path))
}

@MainActor @Test func savingWithoutAShotIsRefusedAndLampNamesStayUnique() throws {
    let (model, _) = try replayModel()
    model.saveCapture()
    #expect(model.store.captures.isEmpty && model.message == "Take at least one shot first.")
    model.addLamp(named: "Warm lamp")
    model.addLamp(named: "  Desk  ")
    #expect(model.lamps.map(\.name) == ["Warm lamp", "Cool lamp", "Desk"])
}

@Test func toneMappingMarksFlaggedPixels() throws {
    var image = try RadianceImage(width: 3, height: 1)
    image.set(0, 0, SIMD3(repeating: 1))
    image.set(1, 0, .zero, flag: RadianceImage.Flag.clipped)
    image.set(2, 0, .zero, flag: RadianceImage.Flag.black)
    let bytes = RadianceRenderer.bytes(image, exposureEV: 0, showFlags: true)
    #expect(bytes[0] == UInt8((pow(0.5, 1 / 2.2) * 255).rounded()))
    #expect(Array(bytes[4..<7]) == [255, 0, 255] && Array(bytes[8..<11]) == [0, 0, 153])
    #expect(RadianceRenderer.bytes(image, exposureEV: 2, showFlags: false)[0] > bytes[0])
    #expect(RadianceRenderer.fraction(image, flag: RadianceImage.Flag.clipped) == 1.0 / 3)
    #expect(RadianceRenderer.mean(image, x: 1, y: 0, radius: 1) == SIMD3(repeating: 1))
    #expect(RadianceRenderer.image(image, exposureEV: 0, showFlags: true)?.width == 3)
}

@Test func bracketExposuresKeepMinimumISOUntilTheTimeLimit() {
    let plan = BracketCamera.exposures(count: 3, stepEV: 2, meteredSeconds: 1.0 / 60, meteredISO: 200,
                                       minSeconds: 1.0 / 10000, maxSeconds: 1.0 / 3, minISO: 50, maxISO: 3200)
    // The metered exposure is 1/15 s at ISO 50. Two stops either side: 1/60, 1/15 and 4/15 s.
    #expect(abs(plan[0].seconds - 1.0 / 60) < 1e-9 && plan[0].iso == 50)
    #expect(abs(plan[1].seconds - 1.0 / 15) < 1e-9 && plan[1].iso == 50)
    #expect(abs(plan[2].seconds - 4.0 / 15) < 1e-9 && plan[2].iso == 50)
    let long = BracketCamera.exposures(count: 3, stepEV: 3, meteredSeconds: 1.0 / 15, meteredISO: 50,
                                       minSeconds: 1.0 / 10000, maxSeconds: 1.0 / 3, minISO: 50, maxISO: 3200)
    // 8/15 s is past the limit, so the time stops at 1/3 s and the ISO makes up the rest.
    #expect(abs(long[2].seconds - 1.0 / 3) < 1e-9 && abs(long[2].iso - 80) < 1e-3)
}

@MainActor @Test func levelAndSteadinessFromMotionValues() {
    #expect(MotionMonitor.tilt(gravity: SIMD3(0, -1, 0)) < 1e-9)
    #expect(MotionMonitor.tilt(gravity: SIMD3(-1, 0, 0)) < 1e-9)
    #expect(abs(MotionMonitor.tilt(gravity: SIMD3(sin(5 * Double.pi / 180), -cos(5 * Double.pi / 180), 0)) - 5) < 1e-6)
    #expect(MotionMonitor.isQuiet(rotation: SIMD3(0.01, 0, 0), acceleration: SIMD3(0, 0.01, 0)))
    #expect(!MotionMonitor.isQuiet(rotation: SIMD3(0.05, 0, 0), acceleration: .zero))
}
