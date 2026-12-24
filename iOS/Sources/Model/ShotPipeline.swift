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
        var bytes: Int
    }

    static func assemble(_ input: ShotInput, shot: String, into directory: URL,
                         remainingBytes: Int = CaptureBundle.maximumBytes) throws -> Output {
        let brackets = input.brackets.sorted { $0.seconds * Double($0.iso) < $1.seconds * Double($1.iso) }
        guard !brackets.isEmpty else { throw SourceError("The camera returned no brackets.") }
        // Reject an oversized RAW set before merging. Count the exact encoded files
        // too, before creating a shot folder or changing the caller's draft.
        var available = remainingBytes
        func reserve(_ bytes: Int) throws {
            guard bytes <= available else {
                throw SourceError("This shot would exceed the capture size limit. The draft is unchanged. Save it first or choose fewer brackets.")
            }
            available -= bytes
        }
        for bracket in brackets { try reserve(bracket.original.count) }
        let radiance = try HDRMerge.merge(brackets.map { HDRMerge.Bracket(image: $0.image, seconds: $0.seconds, iso: $0.iso) })
        var camera = input.camera.scaled(width: radiance.width, height: radiance.height)
        camera.exposureTimes = brackets.map(\.seconds)
        camera.iso = brackets.map(\.iso)
        let image = try radiance.encoded()
        try reserve(image.count)
        let metadata = try camera.encoded()
        try reserve(metadata.count)
        let fm = FileManager.default
        let shots = directory.appendingPathComponent("shots", isDirectory: true)
        try fm.createDirectory(at: shots, withIntermediateDirectories: true)
        let folder = shots.appendingPathComponent(shot, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        var complete = false
        defer { if !complete { try? fm.removeItem(at: folder) } }
        var entries = [(path: String, role: String)]()
        for (k, bracket) in brackets.enumerated() {
            let path = LightReferenceInfo.bracketPath(shot, k, extension: bracket.fileExtension)
            try bracket.original.write(to: directory.appendingPathComponent(path))
            entries.append((path, CaptureBundle.Role.raw))
        }
        try image.write(to: directory.appendingPathComponent(LightReferenceInfo.radiancePath(shot)))
        entries.append((LightReferenceInfo.radiancePath(shot), CaptureBundle.Role.hdr))
        try metadata.write(to: directory.appendingPathComponent(LightReferenceInfo.cameraPath(shot)))
        entries.append((LightReferenceInfo.cameraPath(shot), CaptureBundle.Role.camera))
        complete = true
        return Output(shot: shot, radiance: radiance, camera: camera, linear: input.linear, entries: entries,
                      bytes: remainingBytes - available)
    }
}
