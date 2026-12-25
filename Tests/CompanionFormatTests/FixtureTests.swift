#if !LIGHT_HOSTED_TESTS
import CompanionFixtures
#endif
import CompanionFormat
import Foundation
import Testing

@Test func roomAndLampFilesReadBackWhatWasWritten() throws {
    let room = SyntheticLightReference.room()
    let back = try RoomGLTF.readRoom(RoomGLTF.room(room))
    #expect(back.map(\.name) == ["floor", "wall", "wall-red", "wall-green", "ceiling", "table"])
    #expect(back.map(\.positions) == room.map(\.positions) && back.map(\.indices) == room.map(\.indices))
    for (a, b) in zip(back, room) { let d = a.baseColor - b.baseColor; #expect(max(abs(d.x), abs(d.y), abs(d.z)) < 1e-6) }
    #expect(back.reduce(0) { $0 + $1.triangleCount } == 30)
    #expect(try RoomGLTF.readLamps(RoomGLTF.lights(SyntheticLightReference.lamps())) == SyntheticLightReference.lamps())
    #expect(throws: CaptureError.self) { try RoomGLTF.lights([]) }
    #expect(throws: CaptureError.self) { try RoomGLTF.room([]) }
}

#if os(macOS)
/// The fixture committed for the iPhone replay source must be exactly what the
/// generator writes. Set LIGHT_REFERENCE_WRITE_FIXTURE=1 to regenerate it.
@Test func committedFixtureMatchesTheGenerator() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let fixture = root.appendingPathComponent("iOS/Fixtures/Sample.lightreference", isDirectory: true)
    if ProcessInfo.processInfo.environment["LIGHT_REFERENCE_WRITE_FIXTURE"] == "1" {
        try? FileManager.default.removeItem(at: fixture)
        try FileManager.default.createDirectory(at: fixture.deletingLastPathComponent(), withIntermediateDirectories: true)
        try SyntheticLightReference.write(to: fixture)
    }
    let bundle = try CaptureBundle(url: fixture)
    #expect(bundle.manifest.captureId == SyntheticLightReference.captureId.uuidString)
    for file in try SyntheticLightReference.files() {
        #expect(try bundle.data(file.path) == file.data, "\(file.path) differs from the generator")
        #expect(file.data.count < 2 << 20)
    }
    #expect(bundle.manifest.files.count == 7)
    #expect(try Data(contentsOf: fixture.appendingPathComponent(CaptureBundle.manifestName)) ==
            bundle.manifest.encoded())
}
#endif
