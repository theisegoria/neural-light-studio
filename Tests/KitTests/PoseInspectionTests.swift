import Foundation
import Metal
import Testing
import simd
@testable import StudioKit

private func fixture(_ name: String = "Shutters") throws -> Project {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    var p = try Project.read(Data(contentsOf: root.appendingPathComponent("Examples/\(name).nlightproject")))
    p["epochs"] = 1
    p["rays"] = 8
    return p
}

private func withBake(_ body: (URL, Project, GeometryBake) throws -> Void) throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let p = try fixture()
    let bake = try GeometryBake(p, study: false, corrections: true)
    try bake.export(to: root.appendingPathComponent("States"))
    try p.encoded().write(to: root.appendingPathComponent("Room.nlightproject"))
    try body(root, p, bake)
}

@Suite struct PoseInspectionTests {
    @Test func posedReferenceBlockedPathsAndDecodedValuesUseTheSameHeldOutIDs() throws {
        let p = try fixture("Screen")
        let bake = try GeometryBake(p, study: false, corrections: true)
        try #require(bake.correctionBytes != nil)
        let weights: [Float] = [0.3, 0.79, 0, 0.56]
        let pose = try bake.inspectPose(weights: weights)
        let scene = try bake.geometry.scene(weights)
        let faces = bake.geometry.queries
        let held = faces.indices.filter { $0 % 7 == 3 }
        let expected = try CPUReference.sample(scene, faces, rays: 8, layers: 2, indices: held)
        let walls = try ProbeStudy.wallSamples(scene, faces, indices: held, side: pose.report.side)
        let baseWalls = try ProbeStudy.wallSamples(bake.geometry.source, faces, indices: held, side: pose.report.side)
        #expect(!walls.isEmpty && walls.map(\.index) != baseWalls.map(\.index))
        let receivers = pose.report.receivers
        #expect(receivers.map(\.id) == held)
        #expect(receivers.filter { $0.blockedWeight > 0 }.map(\.id) == walls.map(\.index))
        let stationary = Set(bake.geometry.source.surfaces.map(\.node)).subtracting(bake.geometry.groupByNode.keys)
        let alternate = try StateField(bake.bytes, latent: weights)
        let binary: [Float] = [1, 1, 0, 1]
        let gains = Engine.gains(p)
        for (i, r) in receivers.enumerated() {
            guard stationary.contains(r.node), r.activeRows.allSatisfy({ binary[$0] > 0 }),
                  r.reference == CPUReference.mixed(expected, row: i, gains: gains),
                  r.ordered == bake.field.decode(r.positionMeters, r.normal, gains, weights),
                  r.latent == alternate.decode(r.positionMeters, r.normal, gains, binary),
                  r.corrected == bake.field.decode(r.positionMeters, r.normal, gains, weights, corrections: bake.correctionBytes)
            else { Issue.record("Mismatched held-out receiver \(r.id)"); return }
        }
        let check = try #require(pose.report.methods.first { $0.method == .corrected })
        let corrected = receivers.compactMap(\.corrected)
        let metric = ReferenceError(corrected, reference: receivers.map(\.reference))
        #expect(check.all?.relativeMSE == metric.relativeMSE)
        #expect(check.all?.rmsRGB == metric.rmsRGBDistance && check.all?.peakRGB == metric.peakRGBDistance)
        #expect(check.blocked?.count == walls.count)
        #expect(check.overlap?.count == receivers.count { $0.activeRows.count >= 2 })
        #expect(check.all?.worseThanOrdered == check.worse?.count)
        #expect(try bake.inspectPose(weights: [0,0,0,0]).report.methods.allSatisfy { $0.overlap == nil })
    }

    @Test func rankedViewsShareScaleAndSeparateUnmeasuredGeometry() throws {
        let bake = try GeometryBake(fixture(), study: false, corrections: true)
        let inspection = try bake.inspectPose(weights: [0.56, 0, 0.75, 0])
        let scale = inspection.report.errorScaleRGB
        #expect(scale.isFinite && scale > 0)
        for method in inspection.report.methods {
            for scope in PoseInspection.Scope.allCases {
                let frame = try inspection.frame(method: method.method, scope: scope, display: .error)
                #expect(frame.ranked.count == (method.metrics(scope)?.count ?? 0))
                #expect(frame.ranked.allSatisfy { $0.matches(scope, method: method.method) })
                let errors = frame.ranked.compactMap { $0.error(method.method) }
                #expect(errors == errors.sorted(by: >))
                #expect(frame.mesh.vertices.count > inspection.report.receivers.count * 3)
                if let first = frame.ranked.first {
                    let q = inspection.viewPosition(first)
                    let colors = frame.mesh.vertices[first.id * 3].color
                    #expect(simd_reduce_max(simd_abs(q)) <= 1)
                    #expect(colors.x != colors.z)
                }
            }
        }
        let reference = try inspection.frame(method: .ordered, scope: .all, display: .reference)
        let model = try inspection.frame(method: .ordered, scope: .all, display: .decoded)
        #expect(reference.mesh.vertices.count == model.mesh.vertices.count)
        #expect(reference.mesh.vertices.map(\.color) != model.mesh.vertices.map(\.color))
        let control = reference.mesh.vertices[0].color
        #expect(control.x == control.y && control.y == control.z)
    }

    @Test func noCorrectionNoOpAndDarkPoseAreExplicit() throws {
        var p = try fixture()
        p["warm"] = 0
        p["cool"] = 0
        let bake = try GeometryBake(p, study: false)
        let pose = try bake.inspectPose(weights: [0,0,0,1])
        #expect(pose.report.methods.map(\.method) == [.ordered, .latent])
        #expect(pose.report.methods.allSatisfy { $0.all?.relativeMSE == nil && $0.overlap == nil })
        #expect(pose.report.receivers.allSatisfy { $0.activeRows.isEmpty && $0.corrected == nil })
        #expect(throws: StudioError.self) { try pose.frame(method: .corrected, scope: .all, display: .error) }
        for weights: [Float] in [[1,1,0,0], [1], [0,0,0,.nan], [-1,0,0,0], [0,2,0,0]] {
            #expect(throws: StudioError.self) { try bake.inspectPose(weights: weights) }
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try bake.export(to: folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        let reopened = try PoseInspection(project: p, folder: folder, weights: [0,0,0,1])
        #expect(reopened.report.passesMetalCheck == nil && reopened.report.methods.count == 2)
        try Data([1]).write(to: folder.appendingPathComponent("States.nlrc"))
        #expect(throws: StudioError.self) { try PoseInspection(project: p, folder: folder, weights: [0,0,0,1]) }
    }

    @Test func cliReopensExactBakeWithNewGainsAndRejectsMismatches() throws {
        try withBake { root, p, bake in
            let folder = root.appendingPathComponent("States")
            let file = root.appendingPathComponent("Room.nlightproject")
            let out = root.appendingPathComponent("Pose.json")
            let args = ["state-compare", file.path, folder.path, "0.31,0,0.73,0", "--out", out.path]
            let summary = try Engine.run(args)
            #expect(summary.contains("ordered") && summary.contains("corrected"))
            let data = try Data(contentsOf: out)
            let live = try bake.inspectPose(weights: [0.31,0,0.73,0])
            let second = root.appendingPathComponent("live.json")
            try live.export(to: second)
            #expect(try Data(contentsOf: second) == data)
            #expect(throws: (any Error).self) { try Engine.run(args) }
            #expect(try Data(contentsOf: out) == data)
            var changed = p
            changed["warm"] = 0.37
            changed["rays"] = 16
            changed["exposure"] = 2
            let report = try PoseInspection(project: changed, folder: folder, weights: [0,0,0,0]).report
            #expect(report.gains.first == 0.37 && report.rays == 16)
            changed.stateGroups?[0].pivotMeters.x += 0.1
            #expect(throws: StudioError.self) { try PoseInspection(project: changed, folder: folder, weights: [0,0,0,0]) }
            changed = p
            changed["level"] = changed["level"] == 2 ? 3 : 2
            #expect(throws: StudioError.self) { try PoseInspection(project: changed, folder: folder, weights: [0,0,0,0]) }
            for fileName in ["States.nlight", "States.nlrc"] {
                let url = folder.appendingPathComponent(fileName)
                let original = try Data(contentsOf: url)
                var damaged = original
                damaged[damaged.count - 1] ^= 1
                try damaged.write(to: url)
                #expect(throws: StudioError.self) { try PoseInspection(project: p, folder: folder, weights: [0,0,0,0]) }
                try original.write(to: url)
            }
            try Data("{}".utf8).write(to: folder.appendingPathComponent("Report.json"))
            #expect(throws: StudioError.self) { try PoseInspection(project: p, folder: folder, weights: [0,0,0,0]) }
        }
    }

    @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil, "Requires Metal for decoder parity"))
    func allPoseDecodersAgreeWithMetal() throws {
        let bake = try GeometryBake(fixture("ScreenRig"), study: false, corrections: true)
        var pose = try bake.inspectPose(weights: [0.6,0.4,0,0.7])
        #expect(pose.report.metalDevice == nil && pose.report.methods.allSatisfy { $0.metalPeakRGB == nil })
        try pose.verifyMetal()
        #expect(pose.report.methods.count == 3 && pose.report.metalDevice != nil)
        #expect(pose.report.passesMetalCheck == true)
        var boundary = pose.report
        boundary.methods[0].metalPeakRGB = 0.0001
        #expect(boundary.passesMetalCheck == false)
        #expect(pose.report.methods.allSatisfy { ($0.metalPeakRGB ?? 1) < 0.0001 })
    }
}
