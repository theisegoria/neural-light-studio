import CompanionFormat
import Foundation

/// The path every shot takes, live or replayed: order the brackets, merge them,
/// and write the originals, the radiance image and the camera file.
enum ShotPipeline {
    struct Output: Sendable {
        var shot: String
        var radiance: RadianceImage
        var camera: ShotCamera
        var linear: Bool
        var entries: [(path: String, role: String)]
    }

    static func assemble(_ input: ShotInput, shot: String, into directory: URL) throws -> Output {
        let brackets = input.brackets.sorted { $0.seconds * Double($0.iso) < $1.seconds * Double($1.iso) }
        guard !brackets.isEmpty else { throw SourceError("The camera returned no brackets.") }
        let radiance = try HDRMerge.merge(brackets.map { HDRMerge.Bracket(image: $0.image, seconds: $0.seconds, iso: $0.iso) })
        var camera = input.camera.scaled(width: radiance.width, height: radiance.height)
        camera.exposureTimes = brackets.map(\.seconds)
        camera.iso = brackets.map(\.iso)
        let fm = FileManager.default
        try fm.createDirectory(at: directory.appendingPathComponent("shots/\(shot)"), withIntermediateDirectories: true)
        var entries = [(path: String, role: String)]()
        // The originals are written first, so a merge bug can never lose the source.
        for (k, bracket) in brackets.enumerated() {
            let path = LightReferenceInfo.bracketPath(shot, k, extension: bracket.fileExtension)
            try bracket.original.write(to: directory.appendingPathComponent(path))
            entries.append((path, CaptureBundle.Role.raw))
        }
        try radiance.encoded().write(to: directory.appendingPathComponent(LightReferenceInfo.radiancePath(shot)))
        entries.append((LightReferenceInfo.radiancePath(shot), CaptureBundle.Role.hdr))
        try camera.encoded().write(to: directory.appendingPathComponent(LightReferenceInfo.cameraPath(shot)))
        entries.append((LightReferenceInfo.cameraPath(shot), CaptureBundle.Role.camera))
        return Output(shot: shot, radiance: radiance, camera: camera, linear: input.linear, entries: entries)
    }
}
