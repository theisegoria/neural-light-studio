import Foundation
import Testing
@testable import StudioKit

private func jointExample(_ name: String) throws -> Project {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    var project = try Project.read(Data(contentsOf: root.appendingPathComponent("Examples/\(name).nlightproject")))
    project["rays"] = 8
    project["epochs"] = 1
    return project
}

@Test func jointSolverRegularizesCorrelatedAndMissingRows() {
    var system = StateCorrections.JointSystem(count: 3)
    system.add([1, 1, 0], residual: [2, -4, 8], weight: 1.5)
    system.add([1, 1, 0], residual: [2, -4, 8], weight: 0.5)
    system.solve()
    // With two identical observations and a +2 prior, each equals 1/3 of the residual.
    for (c, value) in [Float(2), -4, 8].enumerated() {
        for row in 0..<2 { #expect(abs(system.coefficient(row, channel: c) - value / 3) < 1e-6) }
        #expect(system.coefficient(2, channel: c) == 0)
    }
}

@Test func jointBasisFollowsReplacementOrderAndLampMasks() {
    let rows = [UInt32(3), 1, 3].enumerated().map { i, mask in
        LightRow(group: i, variant: 0, groupName: "G", baseName: "B", variantName: "V",
                 mask: mask, lower: [0,0,0], upper: [1,1,1], patch: Data())
    }
    let first = StateCorrections.Candidate(i: 0, j: 0, third: nil)
    let pair = StateCorrections.Candidate(i: 0, j: 2, third: nil)
    let triple = StateCorrections.Candidate(i: 0, j: 1, third: 2)
    func value(_ candidate: StateCorrections.Candidate, _ layer: Int) -> Double {
        candidate.influence(weights: [0.5,0.25,0.75], rows: rows, layer: layer, selected: [0,1,2])
    }
    #expect(value(first, 0) == 0.1875)
    #expect(value(first, 1) == 0.25)
    #expect(value(pair, 0) == 0.28125)
    #expect(value(pair, 1) == 0.375)
    #expect(value(triple, 0) == 0.09375)
    #expect(value(triple, 1) == 0)
    #expect(first.poses.count == 3 && pair.poses.count == 9 && triple.poses.count == 27)
}

@Test func jointStateFitDoesNotUseHeldOutReceiversToChooseRows() throws {
    let project = try jointExample("Screen")
    let checked = try GeometryBake(project, jointCorrections: true)
    let training = try GeometryBake(project, study: false, jointCorrections: true)
    let single = try GeometryBake(project, study: false, corrections: true)
    let study = try #require(checked.report.corrections)
    let extra = try #require(checked.correctionBytes)
    #expect(!study.checks.isEmpty && training.report.corrections?.checks.isEmpty == true)
    #expect(checked.jointFitPoses == 102 && single.jointFitPoses == nil)
    #expect(checked.bytes == single.bytes && checked.bytes == training.bytes)
    #expect(extra == training.correctionBytes && extra != single.correctionBytes)
    #expect(extra.count <= study.budget && study.version == 2)
    #expect(study.rows.map(\.trainingReceivers) == single.report.corrections?.rows.map(\.trainingReceivers))
    try checked.field.validateCorrections(extra)
    var groups = try #require(project.stateGroups)
    groups[2].variants[0].offsetMeters = .zero
    var reduced = project
    reduced.stateGroups = groups
    let compact = try GeometryBake(reduced, study: false, jointCorrections: true)
    #expect(compact.correctionVersion == 1 && compact.jointFitPoses == 27)
    #expect(compact.patchSizes[3] == 0)
}

@Test func jointCommandValidatesFitChoicesBeforeWritingAndExportsTheTrainedFile() throws {
    let project = try jointExample("Shutters")
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let input = folder.appendingPathComponent("Source.nlightproject")
    let output = folder.appendingPathComponent("Baked")
    try project.encoded().write(to: input)
    let args = ["state-bake",input.path,"--out",output.path,"--joint-corrections"]
    for flags in [["--corrections"], ["--joint-corrections"], ["--refine-endpoints","--balance-endpoints"]] {
        #expect(throws: StudioError.self) { try Engine.run(args + flags) }
        #expect(!FileManager.default.fileExists(atPath: output.path))
    }
    let summary = try Engine.run(args + ["--condition-decoder"])
    let bake = try GeometryBake(project, study: false, conditionDecoder: true, jointCorrections: true)
    let bytes = try Data(contentsOf: output.appendingPathComponent("States.nlrc"))
    let report = try JSONDecoder().decode(GeometryStudy.self, from: Data(contentsOf: output.appendingPathComponent("Report.json")))
    #expect(summary.contains("Joint fit · 27 training poses"))
    #expect(report.corrections?.jointFitPoses == 27 && report.corrections?.version == 1)
    #expect(bake.correctionBytes == bytes)
    #expect(try Data(contentsOf: output.appendingPathComponent("States.nlight")) == bake.bytes)
}
