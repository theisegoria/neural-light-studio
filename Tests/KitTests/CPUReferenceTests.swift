import Foundation
import simd
import Testing
@testable import StudioKit

@Test func cpuReferencePreservesThinReceiversWhenSubdivisionLosesPrecision() throws {
    // Across a kilometre, this 0.122 mm strip still has two distinct X
    // coordinates, but adding a fourteenth of its width rounds to zero.
    // The last strip is too narrow even before subdivision.
    let width: Float = 1/8192
    let positions: [Float] = [
        0,0,0,       0,1024,0,             0,0,1024,
        0,0,512,     width,0,512,          0,1024,512,
        0,0,256,     1/1_048_576,0,256,    0,1024,256
    ]
    var bytes = Data()
    for x in positions {
        withUnsafeBytes(of:x.bitPattern.littleEndian) { bytes.append(contentsOf:$0) }
    }
    let gltf: [String:Any] = [
        "asset":["version":"2.0"],"scenes":[["nodes":[0]]],"nodes":[["mesh":0]],
        "buffers":[["byteLength":bytes.count,"uri":"data:application/octet-stream;base64,"+bytes.base64EncodedString()]],
        "bufferViews":[["buffer":0,"byteLength":bytes.count]],
        "accessors":[["bufferView":0,"componentType":5126,"count":9,"type":"VEC3",
                      "min":[0,0,0],"max":[width,1024,1024]]],
        "meshes":[["primitives":[["attributes":["POSITION":0]]]]]
    ]
    var project = Project()
    project.input = try JSONSerialization.data(withJSONObject:gltf)
    project["layers"] = 1
    project["rays"] = 8
    let scene = try BakeScene(project)
    try #require(scene.surfaces.count == 2)
    let patches = try scene.patches()
    try #require(patches.count == 196 + 1)
    let strip = patches[196]
    #expect(strip.a == scene.surfaces[1].a && strip.b == scene.surfaces[1].b && strip.c == scene.surfaces[1].c)
    #expect(strip.node == 0 && strip.normal.z > 0.9999)
    let rows = try Engine.cpuSamples(project)
    try #require(rows.count == patches.count * 9)
    #expect(rows.allSatisfy { $0.isFinite })
    #expect(rows[196 * 9 + 5] > 0.9999)
    let held = try Engine.cpuSamples(project,heldOutOnly:true)
    #expect(held.count == 28 * 9)
    #expect(held.prefix(9).elementsEqual(rows[27..<36]))
}

@Test func cpuReferenceMissesAreBlackAndInvalidInputsThrow() throws {
    var room = try BakeScene(Project())
    let floor = try Triangle([0,0,0],[0,0,1],[1,0,0],V3(repeating:1))
    room.surfaces = [floor]
    let rows = try CPUReference.sample(room,[floor],rays:32,layers:32)
    #expect(rows.count == 102 && rows[4] == 1)
    #expect(rows.dropFirst(6).allSatisfy { $0 == 0 })
    #expect(throws: StudioError.self) { try CPUReference.sample(room,[floor],rays:0,layers:1) }
    #expect(throws: StudioError.self) { try CPUReference.sample(room,[floor],rays:8,layers:33) }
    #expect(throws: StudioError.self) { try CPUReference.sample(room,[floor],rays:8,layers:2,indices:[1]) }
    let dark = ReferenceError([.zero],reference:[.zero])
    #expect(dark.relativeMSE == nil && dark.rmsRGBDistance == 0)
}

@Test func heldOutCPUReferencesPreserveGlobalIDsAndLayerOrder() throws {
    let room = try BakeScene(Project())
    let queries = try Array(room.patches().prefix(128))
    let ids = [3,10,17,52,101,115,3]
    for count in [1,2,8,16,32] {
        let selected = try CPUReference.sample(room,queries,rays:16,layers:count,indices:ids)
        let all = try CPUReference.sample(room,queries,rays:16,layers:count)
        let metal = try Sampler.run(room,queries,rays:16,layers:count,batchLimit:23)
        let stride = 6+3*count
        var peak: Float = 0
        for (row,id) in ids.enumerated() {
            let block = selected[(row*stride)..<((row+1)*stride)]
            #expect(block.elementsEqual(all[(id*stride)..<((id+1)*stride)]))
            for k in 0..<count {
                let cpu = CPUReference.layer(selected,row:row,count:count,light:k)
                let gpu = CPUReference.layer(metal,row:id,count:count,light:k)
                peak = max(peak,simd_length(cpu-gpu))
                #expect(simd_reduce_min(cpu) >= 0)
            }
        }
        print("CPU / Metal \(count) layers · peak per lamp \(peak)")
        #expect(peak < 0.0001)
    }
}

@Test func cpuReferenceDemoHeldOutAndMixedGains() throws {
    let project = Project()
    let report = try CPUReport.run(project,compareMetal:false)
    #expect(report.totalCount == 5880 && report.heldOutCount == 840 && report.litCount > 800)
    #expect(report.comparison == nil)
    let scene = try BakeScene(project), queries = try scene.patches()
    let metal = try Sampler.run(scene,queries,rays:32,layers:2)
    let held = queries.indices.filter { $0 % 7 == 3 }
    let reference = try Engine.cpuSamples(project,heldOutOnly:true)
    let gains: [Float] = [0.6,1.1]
    let cpu = held.indices.map { CPUReference.mixed(reference,row:$0,gains:gains) }
    let gpu = held.map { CPUReference.mixed(metal,row:$0,gains:gains) }
    let result = ReferenceError(gpu,reference:cpu)
    print("840 reference locations · peak \(result.peakRGBDistance) · relative MSE \(result.relativeMSE ?? -1)")
    #expect(result.peakRGBDistance < 0.0001)
    #expect((result.relativeMSE ?? 1) < 1e-8)
    var dark = project
    dark["lamp0"] = 0; dark["lamp1"] = 0
    #expect(try CPUReport.run(dark,compareMetal:false).litCount == 0)
}

@Test func editorCPUReferenceUsesTheSameHeldOutMetric() throws {
    var p = Project()
    p["rays"] = 8
    p["epochs"] = 1
    p["lamp1"] = 0.4
    let ui = try Engine.comparison(p,retrain:false,mark:false,cpuReference:true) { _,_ in }
    let study = try CPUReport.run(p,compareMetal:true)
    let measured = try #require(study.comparison?.neural.relativeMSE)
    let displayed = try #require(ui.results.first?.heldOut)
    #expect(abs(measured-displayed) < 1e-10)
    #expect(ui.surfaces.count == 6 && ui.count == study.totalCount)
    var invalid = p
    invalid["layers"] = 1.5
    #expect(throws: StudioError.self) { try Engine.cpuSamples(invalid) }
}

@Test func doorReferencesMeasureIndependentGeometry() throws {
    let result = try DoorStudy.run(Project())
    #expect(result.heldOutCount == 280)
    #expect(result.observations.map(\.degrees) == [0,22.5,45,67.5,90])
    let changed = try #require(result.changedEndpoints)
    #expect(changed.count > 0 && changed.count <= result.heldOutCount)
    #expect(result.observations[0].meanWarmRGBLeft.allSatisfy { $0 == 0 })
    #expect(result.observations[4].meanWarmRGBLeft.allSatisfy { $0 > 0 })
    #expect(result.observations[0].blendedEndpoints.peakRGBDistance == 0)
    #expect(result.observations[4].blendedEndpoints.peakRGBDistance == 0)
    #expect(result.observations[2].blendedEndpoints.peakRGBDistance > 0.01)
    let positions: [V3] = [[0.1,0.4,0.3],[1,0.2,0.8]]
    #expect(DoorStudy.region(points:positions,closed:positions,open:positions,resolution:8) == nil)
    let region = try #require(DoorStudy.region(points:positions,closed:[.zero,.zero],
                                                open:[[0.000001,0,0],[0.02,0,0]],resolution:8))
    #expect(region.count == 1 && region.lowerCell == [7,1,6] && region.upperCellExclusive == [8,2,7])
    var imported = Project()
    imported.input = Data()
    #expect(throws: StudioError.self) { try DoorStudy.run(imported) }
}
