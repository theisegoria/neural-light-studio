#if !LIGHT_HOSTED_TESTS
import CompanionFixtures
#endif
import CompanionFormat
import Foundation
import Testing

func scratch(_ name: String = "bundle") throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("light-reference-tests-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url.appendingPathComponent(name + "." + CaptureBundle.fileExtension, isDirectory: true)
}

private func rewriteManifest(_ bundle: URL, _ change: (inout [String: Any]) -> Void) throws {
    let url = bundle.appendingPathComponent(CaptureBundle.manifestName)
    var object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    change(&object)
    try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: url)
}

@Test func syntheticBundleRoundTrips() throws {
    let url = try scratch()
    let written = try SyntheticLightReference.write(to: url)
    let read = try CaptureBundle(url: url)
    #expect(read.manifest == written.manifest)
    #expect(read.manifest.format == "io.github.theisegoria.lightreference")
    #expect(read.manifest.formatVersion == 1)
    #expect(LightReferenceInfo.shots(read.manifest) == ["01"])
    #expect(read.manifest.files.map(\.role) == ["raw", "raw", "raw", "hdr", "camera", "geometry", "lights"])
    #expect(read.totalBytes < 2 << 20)
    let camera = try ShotCamera(read.data(LightReferenceInfo.cameraPath("01")))
    #expect(camera == SyntheticLightReference.camera())
    let radiance = try RadianceImage(read.data(LightReferenceInfo.radiancePath("01")))
    #expect(radiance == (try SyntheticLightReference.knownRadiance()))
}

@Test func fixtureBytesAreDeterministic() throws {
    let first = try SyntheticLightReference.files(), second = try SyntheticLightReference.files()
    #expect(first.map(\.data) == second.map(\.data))
    #expect(try SyntheticLightReference.manifest().encoded() == SyntheticLightReference.manifest().encoded())
}

@Test func rejectedResealPreservesPreviousManifestAndAcceptsExactLimit() throws {
    let url = try scratch()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let original = try SyntheticLightReference.write(to: url)
    let entries = original.manifest.files.map { ($0.path, $0.role) }
    let index = url.appendingPathComponent(CaptureBundle.manifestName)
    let before = try Data(contentsOf: index)
    var candidate = original.manifest
    candidate.notes = "光\n\""
    let padding = (4 << 20) - (try candidate.encoded().count)
    candidate.notes?.append(String(repeating: "x", count: padding + 1))
    #expect(throws: CaptureError.self) {
        try CaptureBundle.seal(url, entries: entries, manifest: candidate)
    }
    #expect(try Data(contentsOf: index) == before)
    #expect(throws: CaptureError.self) {
        try CaptureBundle.seal(url, entries: entries + [entries[0]], manifest: original.manifest)
    }
    #expect(try Data(contentsOf: index) == before)
    #expect(try CaptureBundle(url: url).manifestSHA256 == original.manifestSHA256)

    candidate.notes?.removeLast()
    let saved = try CaptureBundle.seal(url, entries: entries, manifest: candidate)
    #expect(saved.manifestBytes == 4 << 20)
    #expect(try CaptureBundle(url: url).manifestSHA256 == saved.manifestSHA256)
}

@Test func failedWriteLeavesDestinationFreeForImmediateRetry() throws {
    let url = try scratch()
    let parent = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: parent) }
    let files = try SyntheticLightReference.files()
    let template = SyntheticLightReference.manifest()
    #expect(throws: CaptureError.self) {
        try CaptureBundle.write(to: url, files: files + [files[0]], manifest: template)
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path).isEmpty)
    let saved = try CaptureBundle.write(to: url, files: files, manifest: template)
    #expect(saved.url == url)
    #expect(throws: CaptureError.self) { try SyntheticLightReference.write(to: url) }
    #expect(try CaptureBundle(url: url).manifestSHA256 == saved.manifestSHA256)
}

@Test func hashMismatchRejectsTheWholeBundle() throws {
    let url = try scratch()
    try SyntheticLightReference.write(to: url)
    let camera = url.appendingPathComponent(LightReferenceInfo.cameraPath("01"))
    var bytes = try Data(contentsOf: camera)
    bytes[bytes.count / 2] ^= 1
    try bytes.write(to: camera)
    #expect(throws: CaptureError.self) { try CaptureBundle(url: url) }
}

@Test func checkedCaptureRefusesAReplacementCameraEvenAfterResealing() throws {
    let url = try scratch()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let checked = try SyntheticLightReference.write(to: url)
    let path = LightReferenceInfo.cameraPath("01")
    let original = try checked.data(path)
    var changed = try ShotCamera(original)
    changed.intrinsics[0] += 1
    let replacement = try changed.encoded()
    try #require(replacement.count == original.count)
    try replacement.write(to: url.appendingPathComponent(path), options: .atomic)
    #expect(throws: CaptureError.self) { try checked.data(path) }

    // A newer take can be valid on its own but must not be mixed with the
    // radiance and metadata of the already selected take.
    let latest = try CaptureBundle.seal(url, entries: checked.manifest.files.map { ($0.path, $0.role) },
                                        manifest: checked.manifest)
    #expect(try ShotCamera(latest.data(path)) == changed)
    #expect(throws: CaptureError.self) { try checked.data(path) }
}

@Test func checkedCaptureRefusesChangedRadianceAndAllowsRestoration() throws {
    let url = try scratch()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let checked = try SyntheticLightReference.write(to: url)
    let path = LightReferenceInfo.radiancePath("01")
    let target = url.appendingPathComponent(path)
    let original = try checked.data(path)
    var image = try RadianceImage(original)
    image.set(10, 10, SIMD3(2, 4, 1))
    let changed = try image.encoded()
    try #require(changed.count == original.count && changed != original)
    try changed.write(to: target)
    #expect(throws: CaptureError.self) { try checked.data(path) }
    try original.write(to: target)
    #expect(try checked.data(path) == original)
}

@Test func checkedCaptureVerifiesEveryChunkAndExactLength() throws {
    let url = try scratch()
    let root = url.deletingLastPathComponent()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: root) }
    var files = try SyntheticLightReference.files()
    let path = "shots/01/bracket-large.dng"
    var raw = Data(repeating: 42, count: (1 << 20) + 17)
    files.append((path, CaptureBundle.Role.raw, raw))
    files.append(("empty.bin", "extra", Data()))
    let checked = try CaptureBundle.write(to: url, files: files, manifest: SyntheticLightReference.manifest())
    #expect(try checked.data("empty.bin").isEmpty)
    #expect(throws: CaptureError.self) { try checked.data("unlisted.bin") }
    #expect(try checked.data(path) == raw)
    let target = url.appendingPathComponent(path)
    let identical = root.appendingPathComponent("other.dng")
    try raw.write(to: identical)
    raw[raw.count - 1] ^= 1
    try raw.write(to: target)
    #expect(throws: CaptureError.self) { try checked.data(path) }
    raw[raw.count - 1] ^= 1
    try raw.dropLast().write(to: target)
    #expect(throws: CaptureError.self) { try checked.data(path) }
    raw.append(0)
    try raw.write(to: target)
    #expect(throws: CaptureError.self) { try checked.data(path) }
    try fm.removeItem(at: target)
    try fm.createSymbolicLink(at: target, withDestinationURL: identical)
    #expect(throws: CaptureError.self) { try checked.data(path) }
}

@Test func missingFileAndWrongSizeAreRejected() throws {
    let url = try scratch()
    let bundle = try SyntheticLightReference.write(to: url)
    try FileManager.default.removeItem(at: url.appendingPathComponent(LightReferenceInfo.lightsPath))
    #expect(try CaptureBundle.readManifest(at: url) == bundle.manifest)
    #expect(throws: CaptureError.self) { try CaptureBundle(url: url) }
}

@Test func libraryMetadataBoundsSizesAndRejectsLinkedManifests() throws {
    let url = try scratch()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let bundle = try SyntheticLightReference.write(to: url)
    let file = url.appendingPathComponent(CaptureBundle.manifestName)
    for count in [-1, Int.max, CaptureBundle.maximumBytes] {
        var invalid = bundle.manifest
        invalid.files[0].bytes = count
        try invalid.encoded().write(to: file)
        #expect(throws: CaptureError.self) { try CaptureBundle.readManifest(at: url) }
    }
    var padded = try bundle.manifest.encoded()
    padded.append(Data(repeating: 32, count: 4 << 20))
    try padded.write(to: file)
    #expect(throws: CaptureError.self) { try CaptureBundle.readManifest(at: url) }
    let other = url.appendingPathComponent("other.json")
    try bundle.manifest.encoded().write(to: other)
    try FileManager.default.removeItem(at: file)
    try FileManager.default.createSymbolicLink(at: file, withDestinationURL: other)
    #expect(throws: CaptureError.self) { try CaptureBundle.readManifest(at: url) }
}

@Test func newerFormatVersionNamesBothVersions() throws {
    let url = try scratch()
    try SyntheticLightReference.write(to: url)
    try rewriteManifest(url) { $0["formatVersion"] = 7 }
    do {
        _ = try CaptureBundle(url: url)
        Issue.record("A newer format version was accepted.")
    } catch let error as CaptureError {
        #expect(error.message.contains("7") && error.message.contains("version 1"))
    }
}

@Test func otherFormatsAndUnsafePathsAreRejected() throws {
    let url = try scratch()
    try SyntheticLightReference.write(to: url)
    try rewriteManifest(url) { $0["format"] = "io.github.theisegoria.facecapture" }
    #expect(throws: CaptureError.self) { try CaptureBundle(url: url) }
    for path in ["../escape.json", "/absolute", "shots//camera.json", ".hidden", "manifest.json", "a\\b"] {
        #expect(!CaptureBundle.isSafe(path: path))
    }
    #expect(CaptureBundle.isSafe(path: "shots/01/camera.json"))
}

@Test func unknownManifestFieldsAreIgnoredAndKeptByACopy() throws {
    let url = try scratch()
    try SyntheticLightReference.write(to: url)
    try rewriteManifest(url) { $0["futureField"] = ["kept": true] }
    let bundle = try CaptureBundle(url: url)
    let copy = try bundle.copy(to: url.deletingLastPathComponent().appendingPathComponent("copy.lightreference"))
    let original = try Data(contentsOf: url.appendingPathComponent(CaptureBundle.manifestName))
    #expect(try Data(contentsOf: copy.url.appendingPathComponent(CaptureBundle.manifestName)) == original)
    #expect(String(decoding: original, as: UTF8.self).contains("futureField"))
    #expect(throws: CaptureError.self) { try bundle.copy(to: copy.url) }
}

@Test func aCheckedCopyRefusesAReplacedManifestEvenWithTheSameIDAndPayloads() throws {
    let original = try scratch("selected")
    let root = original.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    try SyntheticLightReference.write(to: original)
    try rewriteManifest(original) { $0["extraNotes"] = ["internal"] }
    let checked = try CaptureBundle(url: original)
    let destination = root.appendingPathComponent("shared.lightreference")
    try rewriteManifest(original) { $0["extraNotes"] = ["external"] }
    let replacement = try CaptureBundle(url: original)
    #expect(replacement.manifest == checked.manifest)
    #expect(throws: CaptureError.self) { try checked.copy(to: destination) }
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == [original.lastPathComponent])
    if !FileManager.default.fileExists(atPath: destination.path) {
        #expect(try replacement.copy(to: destination).manifest == replacement.manifest)
    }
}

@Test func radianceFileRoundTripsAndRejectsDamage() throws {
    var image = try RadianceImage(width: 3, height: 2)
    image.set(1, 1, SIMD3(0.25, 4, 1e-3))
    image.set(2, 0, .zero, flag: RadianceImage.Flag.clipped)
    let data = try image.encoded()
    #expect(try RadianceImage(data) == image)
    #expect(throws: CaptureError.self) { try RadianceImage(data.dropLast(4)) }
    #expect(throws: CaptureError.self) { try RadianceImage(Data("nope".utf8)) }
}

@Test func downsamplingAveragesValidPixelsAndKeepsFlags() throws {
    var image = try RadianceImage(width: 4, height: 2)
    for y in 0..<2 { for x in 0..<2 { image.set(x, y, SIMD3(repeating: Float(x + 2 * y))) } }
    for y in 0..<2 { for x in 2..<4 { image.set(x, y, .zero, flag: RadianceImage.Flag.clipped) } }
    let small = try image.downsampled(maxWidth: 2)
    #expect(small.width == 2 && small.height == 1)
    #expect(small.rgb(0, 0) == SIMD3(repeating: 1.5) && small.flag(0, 0) == RadianceImage.Flag.valid)
    #expect(small.flag(1, 0) == RadianceImage.Flag.clipped)
}

@Test func fractionalPhotoFootprintsConserveLightAndSymmetry() throws {
    var image = try RadianceImage(width: 3, height: 3)
    // Every 1.5 x 1.5 footprint receives a quarter of the centre pixel.
    image.set(1, 1, SIMD3(9, 18, 36))
    let small = try image.downsampled(maxWidth: 2)
    for y in 0..<2 {
        for x in 0..<2 {
            #expect(small.rgb(x, y) == SIMD3(1, 2, 4))
        }
    }
    var matte = [Bool](repeating: true, count: 9)
    matte[4] = false
    let filtered = try image.downsampled(maxWidth: 2, matte: matte)
    #expect(filtered.matte == [true, true, true, true])
    #expect(filtered.image.pixels.allSatisfy { $0 == 0 })
}

@Test func matteCoverageKeepsSensorFlagsSeparateFromReflections() throws {
    var image = try RadianceImage(width: 4, height: 2)
    for y in 0..<2 {
        for x in 0..<4 { image.set(x, y, SIMD3(repeating: y == 0 ? 3 : 90)) }
    }
    let matte = [true, true, true, false, false, false, false, false]
    let filtered = try image.downsampled(maxWidth: 2, matte: matte)
    #expect(filtered.matte == [true, false])
    #expect(filtered.image.rgb(0, 0) == SIMD3(repeating: 3))
    #expect(filtered.image.flag(1, 0) == RadianceImage.Flag.valid)
    image.set(2, 0, .zero, flag: RadianceImage.Flag.black)
    image.set(3, 0, .zero, flag: RadianceImage.Flag.clipped)
    image.set(3, 1, .zero, flag: RadianceImage.Flag.clipped)
    let clipped = try image.downsampled(maxWidth: 2, matte: matte)
    #expect(clipped.image.flag(1, 0) == RadianceImage.Flag.clipped)
    #expect(throws: CaptureError.self) { try image.downsampled(maxWidth: 2, matte: [true]) }
}

@Test func cameraScalingKeepsTheFieldOfView() throws {
    let camera = SyntheticLightReference.camera().scaled(width: 32, height: 24)
    #expect(camera.imageSize == [32, 24] && camera.intrinsics == [32, 32, 16, 12])
    var broken = SyntheticLightReference.camera()
    broken.pose.removeLast()
    #expect(throws: CaptureError.self) { try broken.encoded() }
}

@Test func lightReferenceRefusesLinkedBundlesAndIntermediateFolders() throws {
    let source = try scratch("original")
    let root = source.deletingLastPathComponent()
    let fm = FileManager.default
    defer { try? fm.removeItem(at: root) }
    let capture = try SyntheticLightReference.write(to: source)
    let alias = root.appendingPathComponent("Alias.lightreference")
    try fm.createSymbolicLink(at: alias, withDestinationURL: source)
    #expect(throws: CaptureError.self) { try CaptureBundle(url: alias) }

    let shots = source.appendingPathComponent("shots")
    let moved = root.appendingPathComponent("moved")
    try fm.moveItem(at: shots, to: moved)
    try fm.createSymbolicLink(at: shots, withDestinationURL: moved)
    #expect(throws: CaptureError.self) { try CaptureBundle(url: source) }
    #expect(throws: CaptureError.self) { try capture.data(LightReferenceInfo.cameraPath("01")) }
    let target = root.appendingPathComponent("copied.lightreference")
    #expect(throws: CaptureError.self) { try capture.copy(to: target) }
    #expect(!fm.fileExists(atPath: target.path))
}
