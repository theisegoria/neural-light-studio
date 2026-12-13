import Foundation
import Testing
import simd
@testable import StudioKit

@Test func wideFieldChangesVersionAndPreservesOldFiles() throws {
    var project = Project()
    let original = try project.encoded()
    project["layers"] = 32
    project["lamp31"] = 0.45
    #expect(project.version == 2)
    #expect(try Project.read(project.encoded()) == project)
    project["layers"] = 2
    #expect(try project.encoded() == original)

    let scene = try BakeScene(project)
    let faces = try Array(scene.patches().prefix(120))
    let rows = try Sampler.run(scene, faces, rays: 8, layers: 32, batchLimit: 47)
    #expect(rows.count == 120 * 102)
    let field = try Field(scene: scene, rows: rows, side: 4, layers: 32, epochs: 1)
    #expect(field.bytes[4] == 2)
    var invalid = field.bytes
    invalid[4] = 1
    #expect(throws: StudioError.self) { try Field(invalid) }
    let weights = (0..<32).map { Float($0+1)/32 }
    for face in faces.prefix(8) {
        let point = scene.origin + face.center * scene.extent
        var combined = V3.zero
        for i in weights.indices {
            var solo = [Float](repeating: 0, count: 32)
            solo[i] = weights[i]
            combined += field.decode(point, face.normal, solo)
        }
        #expect(combined == field.decode(point, face.normal, weights))
    }
}

@Test func mergedStudyKeepsGeometryAndLightEnergy() {
    var rows = [Float](repeating: 0, count: 204)
    for k in 0..<rows.count { rows[k] = Float(k+1) }
    for count in [8,16,32] {
        let merged = LayerStudy.merge(rows, into: count)
        let width = 6 + 3*count
        #expect(merged.count == 2 * width)
        for i in 0...1 {
            let start = i*width
            #expect(merged[start..<(start+6)].elementsEqual(rows[(i*102)..<(i*102+6)]))
            for c in 0..<3 {
                var total: Float = 0, expected: Float = 0
                for j in 0..<count { total += merged[start+6+3*j+c] }
                for j in 0..<32 { expected += rows[i*102+6+3*j+c] }
                #expect(total == expected)
            }
        }
    }
}
