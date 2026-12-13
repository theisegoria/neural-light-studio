import Foundation
import LightRuntime
import Testing
@testable import StudioKit

private func sidecar(_ layers: String) -> Data {
    Data(#"{"format":"neurallight.curves","schemaVersion":1,"layers":{\#(layers)}}"#.utf8)
}

@Test func sharedGainEvaluationAndAbsoluteMix() throws {
    let source = sidecar("""
        "lamp0":{"kind":"steady","gain":2.5},
        "lamp1":{"kind":"flicker","gain":2,"rate":13,"depth":0.5,"seed":9},
        "lamp2":{"kind":"fail","gain":1.5,"rate":12,"depth":0.75,"duration":2,"seed":42},
        "lamp3":{"kind":"restore","start":2,"duration":1.5,"gain":2},
        "lamp31":{"kind":"scripted","keys":[[0.5,0],[1,3],[2,0.5]]}
        """)
    var project = Project()
    project["layers"] = 32
    project["lamp7"] = 1.75
    let curves = try LightCurves(source)
    let canonical = try curves.encoded()
    #expect(try LightCurves(canonical).encoded() == canonical)
    let keys: [Float] = [0.5,0,1,3,2,0.5]
    var changes = Set<Float>()
    for time: Float in [0,0.25,0.5,0.75,1,1.5,1.999,2,2.75,3.5,4] {
        let mix = try Engine.applyCurves(source, to: project, at: time)
        let expected = [
            nl_gain(0,time,2.5,0,0,0,0,nil,0),
            nl_gain(1,time,2,13,0.5,1,9,nil,0),
            nl_gain(2,time,1.5,12,0.75,2,42,nil,0),
            nl_gain(3,max(0,time-2),2,0,0,1.5,0,nil,0),
            nl_gain(4,time,1,0,0,0,0,keys,3)
        ]
        for (i,layer) in [0,1,2,3,31].enumerated() {
            #expect(mix["lamp\(layer)"] == Double(expected[i]))
        }
        #expect(mix["lamp7"] == 1.75)
        #expect(try curves.applying(to: mix, at: time) == mix)
        changes.insert(Float(mix["lamp1"]))
    }
    #expect(changes.count > 1)
    #expect(try curves.applying(to: project, at: 0.75)["lamp31"] == 1.5)
    #expect(try curves.applying(to: project, at: 2.75)["lamp3"] == 1)
    #expect(project.values["lamp0"] == nil)
}

@Test func exampleFailureAndRecovery() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let data = try Data(contentsOf: root.appendingPathComponent("Examples/Failure.nlightcurves"))
    let project = Project()
    let dark = try Engine.applyCurves(data, to: project, at: 2)
    #expect(dark["lamp0"] == 0 && dark["lamp1"] == 0)
    let restored = try Engine.applyCurves(data, to: dark, at: 4)
    #expect(restored["lamp0"] == 0 && restored["lamp1"] == 1.25)
    #expect(try Project.read(restored.encoded()) == restored)
}

@Test func rejectsInvalidCurvesAndAbsentLayers() throws {
    let project = Project()
    let missing = sidecar(#""lamp0":{"kind":"steady"},"lamp2":{"kind":"steady"}"#)
    do {
        _ = try Engine.applyCurves(missing, to: project, at: 0)
        Issue.record("Two-layer project accepted lamp2")
    } catch {
        #expect(error.localizedDescription.contains("lamp2"))
    }
    for entry in [
        #""lamp32":{"kind":"steady"}"#,
        #""lamp01":{"kind":"steady"}"#,
        #""lamp0":{"kind":"restore","duration":0}"#,
        #""lamp0":{"kind":"fail"}"#,
        #""lamp0":{"kind":"scripted","keys":[[0,1],[0,2]]}"#,
        #""lamp0":{"kind":"scripted","keys":[[0,4]]}"#,
        #""lamp0":{"kind":"scripted","keys":[[1]]}"#,
        #""lamp0":{"kind":"steady","gain":-1}"#,
        #""lamp0":{"kind":"flicker","depth":1.01}"#,
        #""lamp0":{"kind":"flicker","rate":0}"#,
        #""lamp0":{"kind":"flicker","seed":-1}"#,
        #""lamp0":{"kind":"unknown"}"#,
        ""
    ] {
        #expect(throws: (any Error).self) { try LightCurves(sidecar(entry)) }
    }
    let valid = sidecar(#""lamp0":{"kind":"steady"}"#)
    for time: Float in [-1,.nan,.infinity] {
        #expect(throws: StudioError.self) { try Engine.applyCurves(valid,to:project,at:time) }
    }
}
