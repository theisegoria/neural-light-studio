import Foundation
import Testing
@testable import StudioKit

@Test func projectRoundTrip() throws {
    let document = Project()
    let data = try document.encoded()
    #expect(try Project.read(data) == document)
    let bad = String(decoding: data, as: UTF8.self).replacingOccurrences(of: Studio.identifier, with: "foreign.app")
    #expect(throws: StudioError.self) { try Project.read(Data(bad.utf8)) }
    #expect(throws: (any Error).self) { try Project.read(data.prefix(5)) }
}

@Test func exampleBuildsGeometry() throws {
    let preview = try Engine.preview(Project(), mode: 0, time: 0.25)
    #expect(!preview.mesh.vertices.isEmpty)
    #expect(preview.mesh.vertices.count.isMultiple(of: 3))
    #expect(!preview.metrics.isEmpty)
    #expect(preview.mesh.vertices.allSatisfy { v in
        (0..<3).allSatisfy { v.position[$0].isFinite && v.color[$0].isFinite && v.normal[$0].isFinite }
    })
}
