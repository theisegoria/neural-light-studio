#if !LIGHT_HOSTED_TESTS
import CompanionFixtures
#endif
import CompanionFormat
import CompanionLink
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

@MainActor @Test func resetLaunchIsolatesSettingsCapturesAndTrustedMacs() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("normal-" + UUID().uuidString, isDirectory: true)
    let suite = "LightReferenceTests-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer {
        defaults.removePersistentDomain(forName: suite)
        try? fm.removeItem(at: root)
    }
    // Seed a local trust record directly. No pairing, discovery or Keychain access.
    let secrets = MemorySecretStore()
    let code = PairingCode(leafSHA256: String(repeating: "ab", count: 32), token: String(repeating: "A", count: 43),
                           expires: Date().addingTimeInterval(300), name: "Test Mac")
    let known = try TrustedMacs(store: secrets).trust(code)
    let link = PhoneLink(store: secrets)
    func launch(reset: Bool) -> AppModel {
        AppModel.launch(arguments: reset ? ["-replay", "-resetState"] : ["-replay"],
                        defaults: defaults, link: link, libraryRoot: root)
    }
    let normal = launch(reset: false)
    let saved = CaptureSettings(bracketCount: 2, stepEV: 1.5, mergedWidth: 512)
    normal.settings = saved
    normal.firstRunDone = true
    #expect(normal.link === link && normal.link.macs == [known])
    let original = try #require(normal.store.captures.first)

    let first = launch(reset: true)
    try #require(first.store.root.lastPathComponent.hasPrefix("LightTest-"))
    defer { try? fm.removeItem(at: first.store.root) }
    #expect(first.source.isReplay && first.settings == CaptureSettings() && !first.firstRunDone)
    #expect(first.link !== link && first.link.macs.isEmpty)
    let sample = try #require(first.store.captures.first)
    #expect(sample.url != original.url)
    first.settings.stepEV = 3
    first.firstRunDone = true

    // A second reset must not erase the first launch's library or inherit its state.
    let second = launch(reset: true)
    try #require(second.store.root.lastPathComponent.hasPrefix("LightTest-"))
    defer { try? fm.removeItem(at: second.store.root) }
    #expect(second.store.root != first.store.root && second.link !== first.link)
    #expect(second.settings == CaptureSettings() && !second.firstRunDone && second.link.macs.isEmpty)
    #expect(try CaptureBundle(url: sample.checkedURL()).manifestSHA256 == sample.manifestSHA256)
    #expect(try CaptureBundle(url: original.checkedURL()).manifestSHA256 == original.manifestSHA256)
    let reopened = launch(reset: false)
    #expect(reopened.store.captures == [original])
    #expect(reopened.settings == saved && reopened.firstRunDone)
    #expect(try TrustedMacs(store: secrets).all() == [known])
}

@MainActor @Test func missingReplayFixtureNeverOpensLiveSensors() async throws {
    let model = AppModel.launch(arguments: ["-replay", "-resetState"], fixtureURL: { nil })
    let source = model.source
    // Refuse to start a live source even if this check regresses on a phone.
    try #require(source.isReplay && source.captureSession == nil && source.roomSession == nil)
    let failure = try #require(model.message)
    #expect(failure.contains("missing") && source.capabilities == Capabilities())
    await source.start()
    #expect(source.preview.status == failure)
    await #expect(throws: SourceError.self) { try await source.lock(at: .zero) }
    await model.shoot()
    #expect(model.message == failure && model.draft.shots.isEmpty)
    await source.setRoomTracking(true)
    await model.scanRoom()
    #expect(model.message == failure && model.draft.room.isEmpty)
    #expect(source.captureSession == nil && source.roomSession == nil && model.store.captures.isEmpty)
    source.stop()
}

@MainActor @Test func replayedBracketsMergeToTheKnownRadiance() async throws {
    let (model, source) = try replayModel()
    await source.start()
    #expect(source.preview.image != nil && source.preview.overlay != nil && source.preview.steady)
    #expect(source.preview.clippedFraction > 0)
    let input = try await source.shoot(BracketPlan(count: 3, stepEV: 2, mergedWidth: 1024))
    #expect(input.brackets.count == 3 && input.linear)
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("shot-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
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

@MainActor @Test func shotBudgetCountsEveryFileBeforeCreatingTheShotFolder() async throws {
    let (_, source) = try replayModel()
    let input = try await source.shoot(BracketPlan(count: 3, stepEV: 2, mergedWidth: 1024))
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.appendingPathComponent("budget-" + UUID().uuidString)
    defer { try? fm.removeItem(at: folder) }
    let first = try ShotPipeline.assemble(input, shot: "01", into: folder)
    let payload = try first.entries.map { try Data(contentsOf: folder.appendingPathComponent($0.path)) }
    let bytes = payload.reduce(0) { $0 + $1.count }
    #expect(first.bytes == bytes)
    for limit in [0, bytes - 1] {
        #expect(throws: SourceError.self) {
            try ShotPipeline.assemble(input, shot: "02", into: folder, remainingBytes: limit)
        }
        #expect(!fm.fileExists(atPath: folder.appendingPathComponent("shots/02").path))
    }
    let second = try ShotPipeline.assemble(input, shot: "02", into: folder, remainingBytes: bytes)
    #expect(second.bytes == bytes)
    for (entry, original) in zip(first.entries, payload) {
        #expect(try Data(contentsOf: folder.appendingPathComponent(entry.path)) == original)
    }
}

@MainActor @Test func publishingEndsDraftOwnershipEvenIfFilesRenamesTheSavedCapture() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? fm.removeItem(at: root) }
    let store = CaptureStore(root: root.appendingPathComponent("Library", isDirectory: true))
    let stage = root.appendingPathComponent("Draft", isDirectory: true)
    let saved = try SyntheticLightReference.write(to: stage)
    var committed: [URL] = []
    let renamed = store.root.appendingPathComponent("Renamed.lightreference", isDirectory: true)
    do {
        _ = try store.adopt(saved, name: "Room") { target in
            committed.append(target)
            try? fm.moveItem(at: target, to: renamed)
        }
        Issue.record("The original name is no longer in the library.")
    } catch let error as CaptureError {
        #expect(error.message.contains("was saved"))
    }
    #expect(committed.count == 1)
    #expect(!fm.fileExists(atPath: stage.path))
    #expect(try CaptureBundle(url: renamed).manifestSHA256 == saved.manifestSHA256)
    #expect(store.captures.map(\.manifestSHA256) == [saved.manifestSHA256])
}

@MainActor @Test func oversizedNotesKeepTheShotForRetryWithoutRetakingIt() async throws {
    let (model, _) = try replayModel()
    defer {
        model.discardDraft()
        try? FileManager.default.removeItem(at: model.store.root)
    }
    await model.shoot()
    await model.scanRoom()
    let previous = model.draft
    let bytes = model.shotBytes
    try #require(previous.shots.count == 1 && bytes > 0 && !previous.room.isEmpty && !model.placedLamps.isEmpty)
    // The common and studio fields both contain the notes. JSON also escapes quotes.
    model.notes = String(repeating: "光\"", count: 420_000)
    model.saveCapture()
    #expect(model.store.captures.isEmpty)
    #expect(model.message?.contains("4 MiB") == true)
    #expect(model.draft == previous && model.shotBytes == bytes && !model.notes.isEmpty)

    // Neither stale geometry nor an old lamp position should follow the
    // corrected capture into Files or prevent a subsequent library deletion.
    model.draft.room = []
    for index in model.lamps.indices { model.lamps[index].position = nil }
    model.notes = "テスト"
    model.saveCapture()
    let stored = try #require(model.store.captures.first)
    let reopened = try CaptureBundle(url: stored.url)
    #expect(reopened.manifest.notes == "テスト" && reopened.manifest.studio.notes == "テスト")
    #expect(LightReferenceInfo.shots(reopened.manifest) == ["01"])
    #expect(model.draft.shots.isEmpty && model.shotBytes == 0)
    for path in [LightReferenceInfo.roomPath, LightReferenceInfo.lightsPath] {
        #expect(reopened.manifest.file(path) == nil)
        #expect(!FileManager.default.fileExists(atPath: stored.url.appendingPathComponent(path).path))
    }
    try await model.store.delete(stored)
    #expect(model.store.captures.isEmpty)
}

@MainActor @Test func rejectedBracketSetKeepsEarlierShotsAndRoomSaveable() async throws {
    let (probe, source) = try replayModel()
    defer { probe.discardDraft() }
    await probe.shoot()
    await probe.scanRoom()
    try #require(probe.shotBytes > 0 && !probe.draft.room.isEmpty)
    let room = try RoomGLTF.room(probe.draft.room).count
    let lights = try RoomGLTF.lights(probe.placedLamps).count
    // A tiny fixture exercises the exact one-byte-over boundary with no large allocation.
    let limit = 2 * probe.shotBytes + room + lights - 1
    let model = AppModel(source: source, store: probe.store, captureByteLimit: limit)
    defer {
        model.discardDraft()
        try? FileManager.default.removeItem(at: model.store.root)
    }
    model.lamps = probe.lamps
    await model.scanRoom()
    await model.shoot()
    let previous = model.draft
    try #require(previous.shots.count == 1 && !previous.room.isEmpty)
    await model.shoot()
    #expect(model.message?.contains("size limit") == true)
    #expect(!model.busy && model.draft == previous && model.shotBytes == probe.shotBytes)
    model.saveCapture()
    let stored = try #require(model.store.captures.first)
    let bundle = try CaptureBundle(url: stored.url)
    #expect(bundle.totalBytes == probe.shotBytes + room + lights)
    #expect(LightReferenceInfo.shots(bundle.manifest) == ["01"])
    #expect(!FileManager.default.fileExists(atPath: stored.url.appendingPathComponent("shots/02").path))
    #expect(model.shotBytes == 0 && model.draft.shots.isEmpty)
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
    let request = model.requestReview(stored)
    let loaded = try await model.open(request) { selected in
        #expect(!Thread.isMainThread)
        return try CaptureContent(reviewing: selected)
    }
    #expect(loaded && model.opening == nil)
    let reviewed = try #require(model.opened)
    #expect(reviewed.shots.count == 2 && reviewed.room.count == 6 && reviewed.lamps.count == 2)
    #expect(model.store.storageBytes == bundle.totalBytes)
    #expect(model.notes.isEmpty && model.surfaceColors.isEmpty)
    try await model.store.deleteAll(confirmed: model.store.captures)
    #expect(model.store.captures.isEmpty && !FileManager.default.fileExists(atPath: stored.url.path))
}

@MainActor @Test func busyDraftCannotBeSavedOrDiscardedDuringCapture() async throws {
    let (model, _) = try replayModel()
    await model.shoot()
    let draft = model.draft
    #expect(draft.shots.count == 1)
    model.busy = true
    model.discardDraft()
    model.saveCapture()
    #expect(model.draft == draft && model.store.captures.isEmpty)
    model.busy = false
    model.discardDraft()
    #expect(model.draft.shots.isEmpty)
}

@MainActor @Test func libraryCopiesStaySeparateAndOldRowsCannotRemoveReplacements() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? fm.removeItem(at: root) }
    let store = CaptureStore(root: root)
    let first = root.appendingPathComponent("A.lightreference", isDirectory: true)
    let second = root.appendingPathComponent("B.lightreference", isDirectory: true)
    let bundle = try SyntheticLightReference.write(to: first)
    try bundle.copy(to: second)
    store.reload()
    #expect(Set(store.captures.map(\.id)).count == 2)
    #expect(store.storageBytes == bundle.totalBytes * 2)
    #expect(try store.importCopy(of: bundle, name: "Replay") == nil)
    let old = try #require(store.captures.first { $0.url.lastPathComponent == first.lastPathComponent })
    try fm.moveItem(at: first, to: root.appendingPathComponent("backup"))
    try CaptureBundle(url: second).copy(to: first)
    #expect(throws: CaptureError.self) { try old.checkedURL() }
    await #expect(throws: CaptureError.self) { try await store.delete(old) }
    #expect(try CaptureBundle(url: first).manifest == bundle.manifest)
    #expect(!store.captures.contains(old))
    let current = try #require(store.captures.first { $0.url.lastPathComponent == first.lastPathComponent })
    try await store.delete(current)
    #expect(store.captures.count == 1 && fm.fileExists(atPath: second.path))
}

@Test func sharingExportsOnlyVerifiedFilesAndReleasesTheTemporaryPackage() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? fm.removeItem(at: root) }
    let url = root.appendingPathComponent("Example.lightreference", isDirectory: true)
    let checked = try SyntheticLightReference.write(to: url)
    let stored = try StoredCapture(at: url)
    try Data("Private notes".utf8).write(to: url.appendingPathComponent("private.txt"))
    try Data("Private scratch".utf8).write(to: url.appendingPathComponent("shots/01/scratch.txt"))
    var share: PreparedCaptureShare? = try await stored.prepareShare(in: root)
    let copy = try #require(share?.url)
    #expect(copy != url && copy.lastPathComponent == url.lastPathComponent)
    #expect(try CaptureBundle(url: copy).manifest == checked.manifest)
    for path in ["private.txt", "shots/01/scratch.txt"] {
        #expect(!fm.fileExists(atPath: copy.appendingPathComponent(path).path))
        #expect(fm.fileExists(atPath: url.appendingPathComponent(path).path))
    }
    let payload = url.appendingPathComponent(LightReferenceInfo.radiancePath("01"))
    var bytes = try Data(contentsOf: payload)
    bytes[0] ^= 1
    try bytes.write(to: payload)
    #expect(try CaptureBundle(url: copy).manifest == checked.manifest)
    await #expect(throws: CaptureError.self) { try await stored.prepareShare(in: root) }
    share = nil
    #expect(try fm.contentsOfDirectory(atPath: root.path) == [url.lastPathComponent])
}

@Test func changedManifestInvalidatesShareEvenWhenTheVisibleFieldsStillMatch() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? fm.removeItem(at: root) }
    let url = root.appendingPathComponent("Example.lightreference", isDirectory: true)
    try SyntheticLightReference.write(to: url)
    let stored = try StoredCapture(at: url)
    let file = url.appendingPathComponent(CaptureBundle.manifestName)
    var manifest = try Data(contentsOf: file)
    manifest.append(32)
    try manifest.write(to: file, options: .atomic)
    #expect(try StoredCapture(at: url).manifest == stored.manifest)
    #expect(throws: CaptureError.self) { try stored.checkedURL() }
    await #expect(throws: CaptureError.self) { try await stored.prepareShare(in: root) }
    #expect(try fm.contentsOfDirectory(atPath: root.path) == [url.lastPathComponent])
}

@MainActor @Test func changedLibraryInvalidatesDeleteAllBeforeRemovingAnything() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? fm.removeItem(at: root) }
    let store = CaptureStore(root: root)
    let first = root.appendingPathComponent("A.lightreference", isDirectory: true)
    let second = root.appendingPathComponent("B.lightreference", isDirectory: true)
    let bundle = try SyntheticLightReference.write(to: first)
    store.reload()
    let confirmed = store.captures
    try bundle.copy(to: second)
    await #expect(throws: CaptureError.self) { try await store.deleteAll(confirmed: confirmed) }
    #expect(store.captures.count == 2)
    #expect(fm.fileExists(atPath: first.path) && fm.fileExists(atPath: second.path))
    try await store.deleteAll(confirmed: store.captures)
    #expect(store.captures.isEmpty)
}

@MainActor @Test func savingWithoutAShotIsRefusedAndLampNamesStayUnique() throws {
    let (model, _) = try replayModel()
    model.saveCapture()
    #expect(model.store.captures.isEmpty && model.message == "Take at least one shot first.")
    model.addLamp(named: "Warm lamp")
    model.addLamp(named: "  Desk  ")
    #expect(model.lamps.map(\.name) == ["Warm lamp", "Cool lamp", "Desk"])
}

@MainActor @Test func reviewReturnsToTheDraftWhenAnOpenedCaptureDisappears() async throws {
    let (model, _) = try replayModel()
    let store = model.store
    defer { try? FileManager.default.removeItem(at: store.root) }
    let first = store.root.appendingPathComponent("A.lightreference", isDirectory: true)
    let second = store.root.appendingPathComponent("B.lightreference", isDirectory: true)
    let bundle = try SyntheticLightReference.write(to: first)
    try bundle.copy(to: second)
    store.reload()
    let a = try #require(store.captures.first { $0.url.lastPathComponent == first.lastPathComponent })
    let b = try #require(store.captures.first { $0.url.lastPathComponent == second.lastPathComponent })
    let firstReview = try await model.open(model.requestReview(a))
    #expect(firstReview)
    try FileManager.default.removeItem(at: second)
    let removed = model.requestReview(b)
    await #expect(throws: CaptureError.self) { try await model.open(removed) }
    #expect(model.opened == nil && model.content == model.draft)
    let secondReview = try await model.open(model.requestReview(a))
    #expect(secondReview)
    try await store.delete(a)
    #expect(model.opened == nil && model.content == model.draft)
}

@MainActor @Test func cancelledReviewAndSupersededRetryLeaveTheDraftAndNewSelectionAlone() async throws {
    let (model, _) = try replayModel()
    let store = model.store
    defer { try? FileManager.default.removeItem(at: store.root) }
    _ = try SyntheticLightReference.write(to: store.root.appendingPathComponent("Lamp.lightreference", isDirectory: true))
    store.reload()
    let selected = try #require(store.captures.first)
    model.message = "Draft retained"
    let first = model.requestReview(selected)
    let cancelled = Task { @MainActor in
        try await model.open(first) { capture in
            let result = try CaptureContent(reviewing: capture)
            // Cancel after decoding, immediately before the result returns to the Library.
            withUnsafeCurrentTask { $0?.cancel() }
            return result
        }
    }
    let didOpen = try await cancelled.value
    #expect(!didOpen && model.opening == nil && model.opened == nil)
    #expect(model.message == "Draft retained" && model.content == model.draft)

    let abandoned = model.requestReview(selected)
    model.cancelOpening()
    let retry = model.requestReview(selected)
    let stale = try await model.open(abandoned)
    #expect(!stale && model.opening?.id == retry.id && model.opened == nil)
    let reopened = try await model.open(retry)
    #expect(reopened && model.reviewID == selected.id && model.message == nil)
}

@MainActor @Test func reviewRefusesAResealedShotUntilTheNewTakeIsSelected() async throws {
    let (model, _) = try replayModel()
    let store = model.store
    defer { try? FileManager.default.removeItem(at: store.root) }
    let url = store.root.appendingPathComponent("Lamp.lightreference", isDirectory: true)
    let bundle = try SyntheticLightReference.write(to: url)
    store.reload()
    let selected = try #require(store.captures.first)
    try store.checkCurrent(selected)

    // Same directory and capture UUID. Only the camera and its manifest entry changed.
    var camera = SyntheticLightReference.camera()
    camera.intrinsics[0] += 1
    let replacementBytes = try camera.encoded()
    let request = model.requestReview(selected)
    await #expect(throws: CaptureError.self) {
        try await model.open(request) { capture in
            let old = try CaptureContent(reviewing: capture)
            // Files reseals the same folder after the last payload was read.
            try replacementBytes.write(to: url.appendingPathComponent(LightReferenceInfo.cameraPath("01")), options: .atomic)
            try CaptureBundle.seal(url, entries: bundle.manifest.files.map { ($0.path, $0.role) }, manifest: bundle.manifest)
            return old
        }
    }
    #expect(throws: CaptureError.self) { try CaptureContent(reviewing: selected) }
    #expect(model.opening == nil && model.opened == nil && model.content == model.draft)
    let replacement = try #require(store.captures.first)
    #expect(replacement.id == selected.id && replacement.manifestSHA256 != selected.manifestSHA256)
    let reopened = try await model.open(model.requestReview(replacement))
    #expect(reopened)
    #expect(model.opened?.shots.first?.camera == camera)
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

@MainActor @Test func extraFilesAndChangedImagesPreventDestructiveLibraryActions() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? fm.removeItem(at: root) }
    let first = root.appendingPathComponent("A.lightreference")
    let second = root.appendingPathComponent("B.lightreference")
    let bundle = try SyntheticLightReference.write(to: first)
    try bundle.copy(to: second)
    let store = CaptureStore(root: root)
    let selected = store.captures
    #expect(selected.count == 2)
    let last = try #require(selected.last)
    let note = last.url.appendingPathComponent("shots/01/.notes")
    try Data("private".utf8).write(to: note)
    await #expect(throws: CaptureError.self) { try await store.deleteAll(confirmed: selected) }
    #expect(try String(contentsOf: note, encoding: .utf8) == "private")
    #expect(store.captures == selected && !store.deleting)
    try fm.removeItem(at: note)
    let image = last.url.appendingPathComponent(LightReferenceInfo.radiancePath("01"))
    var data = try Data(contentsOf: image)
    data[0] ^= 1
    try data.write(to: image)
    await #expect(throws: CaptureError.self) { try await store.delete(last) }
    #expect(try Data(contentsOf: image) == data)
    #expect(store.captures == selected && !store.deleting)
}

@Test func reviewExposureUsesTheSamePixelsAndStopsCancelledWork() async throws {
    var image = try RadianceImage(width: 4097, height: 1)
    image.set(0, 0, [0.125, 0.2, 6])
    image.set(1, 0, .zero, flag: RadianceImage.Flag.clipped)
    image.set(2, 0, .zero, flag: RadianceImage.Flag.black)
    image.set(3, 0, .zero, flag: RadianceImage.Flag.empty)
    image.set(4096, 0, [1, 2, 3])
    for ev in [-10.0, 0.0, 2.5, 10.0] {
        for flags in [false, true] {
            let preview = try await RadianceRenderer.reviewImage(image, exposureEV: ev, showFlags: flags)
            let bytes = try #require(preview?.dataProvider?.data) as Data
            #expect(bytes == Data(RadianceRenderer.bytes(image, exposureEV: ev, showFlags: flags)))
            let expected: [UInt8] = flags ? [255,0,255,255,0,0,153,255,64,64,64,255]
                                          : [255,255,255,255,0,0,0,255,64,64,64,255]
            #expect(Array(bytes[4..<16]) == expected)
        }
    }
    let cancelled = Task { [image] in
        withUnsafeCurrentTask { $0?.cancel() }
        _ = try await RadianceRenderer.reviewImage(image, exposureEV: 0, showFlags: true)
    }
    await #expect(throws: CancellationError.self) { try await cancelled.value }
}

/// Exercise both edges of every exposure interval, intermediate values,
/// all 255 half-byte transitions, and the scalar fallback beyond the table.
private func toneBoundaryFixture() throws -> RadianceImage {
    var image = try RadianceImage(width: 256, height: 257)
    let first = Float(0x1p-20).bitPattern
    for i in 0..<32_768 {
        let low = first + UInt32(i) * 8192
        image.set(i % 256, i / 256, [Float(bitPattern: low), Float(bitPattern: low + 4096), Float(bitPattern: low + 8191)])
        image.set(i % 256, 128 + i / 256, [Float(bitPattern: low + 1), Float(bitPattern: low + 512), Float(bitPattern: low + 8190)])
    }
    for i in 0..<255 {
        let normalized = pow((Float(i) + 0.5) / 255, Float(2.2))
        let linear = normalized / (1 - normalized)
        image.set(i, 256, [linear.nextDown, linear, linear.nextUp])
    }
    image.set(255, 256, [0, Float.leastNormalMagnitude, Float(0x1p22)])
    return image
}

@Test func fullResolutionExposureMatchesScalarToneCurveAtByteBoundaries() async throws {
    let image = try toneBoundaryFixture()
    let card = RadianceRenderer.mean(image, x: 120, y: 64, radius: 2)
    for ev in [-10.0, 0.0, 2.5, 10.0] {
        let preview = try await RadianceRenderer.reviewImage(image, exposureEV: ev, showFlags: true)
        let bytes = try #require(preview?.dataProvider?.data) as Data
        let gain = Float(pow(2, ev))
        try #require(bytes.count == image.pixels.count)
        for i in bytes.indices {
            let linear = image.pixels[i] * gain
            let expected: UInt8 = i % 4 == 3 ? 255 : UInt8((pow(linear / (linear + 1), 1 / 2.2) * 255).rounded())
            if bytes[i] != expected {
                Issue.record("EV \(ev), byte \(i) expected \(expected) but received \(bytes[i])")
                return
            }
        }
    }
    #expect(RadianceRenderer.mean(image, x: 120, y: 64, radius: 2) == card)
}

// MARK: Captures that weren't saved when the app ended

/// A model on the same folders is what the next start of the app gets.
@MainActor private func restarted(_ model: AppModel) -> AppModel {
    AppModel(source: model.source, store: CaptureStore(root: model.store.root))
}

/// Every shot also has a random identity for its preview, so two readings of one shot are never equal as a whole.
@MainActor private func sameShots(_ a: AppModel, _ b: AppModel) -> Bool {
    a.draft.shots.elementsEqual(b.draft.shots) {
        $0.id == $1.id && $0.radiance == $1.radiance && $0.camera == $1.camera && $0.lampsOn == $1.lampsOn && $0.linear == $1.linear
    }
}

@MainActor private func removeFolders(_ model: AppModel) {
    try? FileManager.default.removeItem(at: model.store.root)
    try? FileManager.default.removeItem(at: model.store.drafts)
}

@MainActor @Test func anUnfinishedCaptureGoesOnAtTheNextStart() async throws {
    let (model, _) = try replayModel()
    defer { removeFolders(model) }
    #expect(model.unfinished == nil)
    model.lamps[1].isOn = false
    await model.shoot()
    #expect(restarted(model).unfinished?.list?.shots.map(\.id) == ["01"], "listed right after the shot")
    model.lamps[1].isOn = true
    await model.shoot()
    await model.scanRoom()
    model.setGrayCard(shot: "01", rgb: SIMD3(0.2, 0.3, 0.4))
    model.setBaseColor(SIMD3(0.1, 0.2, 0.3), for: "wall")
    model.notes = "half done"

    let next = restarted(model)
    let found = try #require(next.unfinished)
    #expect(found.canSave && found.hasRoom && next.draft.shots.isEmpty)
    await next.resume(found)
    #expect(next.unfinished == nil && next.shotBytes == model.shotBytes)
    #expect(sameShots(next, model) && next.draft.grayCard == model.draft.grayCard)
    #expect(next.draft.room.map(\.name) == model.draft.room.map(\.name))
    #expect(next.draft.room.first { $0.name == "wall" }?.baseColor == SIMD3(0.1, 0.2, 0.3))
    #expect(next.lamps.map(\.name) == model.lamps.map(\.name) && next.lamps.map(\.position) == model.lamps.map(\.position))
    #expect(next.notes == "half done")
    await next.shoot()
    #expect(next.draft.shots.map(\.id) == ["01", "02", "03"])
    next.saveCapture()
    let stored = try #require(next.store.captures.first)
    let bundle = try CaptureBundle(url: stored.url)
    #expect(LightReferenceInfo.shots(bundle.manifest) == ["01", "02", "03"])
    #expect(bundle.manifest.studio.lampsOn["01"] == ["Warm lamp"])
    #expect(restarted(next).unfinished == nil, "a saved capture isn't offered again")
    try await next.store.delete(stored)
}

@MainActor @Test func anUnfinishedCaptureCanBeSavedOrDeletedAtOnce() async throws {
    let (model, _) = try replayModel()
    defer { removeFolders(model) }
    await model.shoot()
    let saving = restarted(model)
    await saving.resume(try #require(saving.unfinished), saving: true)
    #expect(saving.store.captures.count == 1 && saving.draft.shots.isEmpty)

    let (other, _) = try replayModel()
    defer { removeFolders(other) }
    await other.shoot()
    let deleting = restarted(other)
    let found = try #require(deleting.unfinished)
    deleting.delete(found)
    #expect(deleting.unfinished == nil && !FileManager.default.fileExists(atPath: found.folder.files.path))
    #expect(restarted(other).unfinished == nil)
}

@MainActor @Test func aDiscardedCaptureIsNotOfferedAgain() async throws {
    let (model, _) = try replayModel()
    defer { removeFolders(model) }
    await model.shoot()
    model.discardDraft()
    #expect(restarted(model).unfinished == nil)
}

@MainActor @Test func remainsOfAnUnfinishedShotGoButADamagedShotStays() async throws {
    let fm = FileManager.default
    let (model, _) = try replayModel()
    defer { removeFolders(model) }
    await model.shoot()
    await model.shoot()
    let files = try #require(restarted(model).unfinished).folder.files
    let remains = files.appendingPathComponent("shots/03", isDirectory: true)
    try fm.createDirectory(at: remains, withIntermediateDirectories: false)
    try Data("half".utf8).write(to: remains.appendingPathComponent("bracket-1.dng"))
    let damaged = files.appendingPathComponent(LightReferenceInfo.radiancePath("02"))
    try Data("damaged".utf8).write(to: damaged)

    let next = restarted(model)
    await next.resume(try #require(next.unfinished))
    #expect(next.draft.shots.map(\.id) == ["01"] && next.message?.contains("shot 02") == true)
    #expect(!fm.fileExists(atPath: remains.path) && next.message?.contains("Shot 03 wasn't finished") == true)
    await next.shoot()
    #expect(next.draft.shots.map(\.id) == ["01", "03"])
    #expect(try Data(contentsOf: damaged) == Data("damaged".utf8))
}

/// The app can end between the last file of a shot and the list, and a full disk can stop the list alone.
@MainActor @Test func aFinishedShotThatWasNotListedIsNotLost() async throws {
    let (model, _) = try replayModel()
    defer { removeFolders(model) }
    await model.shoot()
    let first = try #require(restarted(model).unfinished)
    let folder = first.folder
    var before = try #require(first.list)
    model.lamps[1].isOn = false
    await model.shoot()
    let whole = try #require(restarted(model).unfinished?.list)
    #expect(whole.pending == nil && whole.shots.count == 2)

    before.pending = .init(id: "02", lampsOn: whole.shots[1].lampsOn, linear: whole.shots[1].linear)
    try folder.write(before)
    let next = restarted(model)
    await next.resume(try #require(next.unfinished))
    #expect(sameShots(next, model) && next.shotBytes == model.shotBytes)
    next.saveCapture()
    let bundle = try CaptureBundle(url: try #require(next.store.captures.first).url)
    #expect(bundle.totalBytes >= model.shotBytes && bundle.manifest.files(role: "raw").count == 6)
    #expect(bundle.manifest.studio.lampsOn["02"] == ["Warm lamp"])

    // Without a note about it, the shot can't be used, but its files stay.
    let (other, _) = try replayModel()
    defer { removeFolders(other) }
    await other.shoot()
    let found = try #require(restarted(other).unfinished)
    try found.folder.write(DraftFolder.List())
    let last = restarted(other)
    await last.resume(try #require(last.unfinished))
    #expect(last.draft.shots.isEmpty && last.message?.contains("shot 01") == true && found.folder.isComplete("01"))
    await last.shoot()
    #expect(last.draft.shots.map(\.id) == ["02"])
}

@MainActor @Test func aListFromANewerVersionOrADamagedOneIsKept() async throws {
    let (model, _) = try replayModel()
    defer { removeFolders(model) }
    await model.shoot()
    let folder = try #require(restarted(model).unfinished).folder
    for text in [#"{"version":2}"#, "{"] {
        try Data(text.utf8).write(to: folder.list)
        let next = restarted(model)
        let found = try #require(next.unfinished)
        #expect(found.list == nil && !found.canSave)
        await next.resume(found)
        #expect(next.draft.shots.isEmpty)
        #expect(try Data(contentsOf: folder.list) == Data(text.utf8))
        #expect(FileManager.default.fileExists(atPath: folder.files.appendingPathComponent(LightReferenceInfo.radiancePath("01")).path))
    }
}

@MainActor @Test func resetLaunchesHaveDraftsOfTheirOwn() {
    let first = AppModel.launch(arguments: ["-replay", "-resetState"]), second = AppModel.launch(arguments: ["-replay", "-resetState"])
    #expect(first.store.drafts != second.store.drafts)
    for model in [first, second] {
        #expect(model.store.drafts.path.hasPrefix(FileManager.default.temporaryDirectory.path))
        #expect(model.store.drafts != CaptureStore().drafts)
        removeFolders(model)
    }
}
