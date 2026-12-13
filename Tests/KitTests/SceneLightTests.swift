import Foundation
import simd
import Testing
@testable import StudioKit

// Tests whose names end in "Metal" need a GPU. Every other test here traces on the CPU.

private func ringProject(_ count: Int, layers: Int? = nil) throws -> Project {
    var p = Project()
    let scene = try BakeScene(p)
    let lights = RigLight.ring(count).enumerated().map { i,light in
        SceneLight(name:"Ring \(i+1)",positionMeters:scene.origin+light.position*scene.extent,color:light.color)
    }
    try p.setLights(lights,layers:layers)
    return p
}

private func peak(_ a: [Float], _ b: [Float]) -> Float {
    zip(a,b).reduce(0) { max($0,abs($1.0-$1.1)) }
}

private let punctual = """
{
  "asset": {"version": "2.0"},
  "scene": 0,
  "scenes": [{"nodes": [0, 4, 5]}],
  "nodes": [
    {"name": "Rig", "translation": [1, 0, 1], "scale": [2, 2, 2], "children": [1, 2, 3]},
    {"name": "Key node", "translation": [0.25, 0.5, 0], "extensions": {"KHR_lights_punctual": {"light": 0}}},
    {"name": "Fill node", "translation": [-0.25, 0.75, 0.125], "extensions": {"KHR_lights_punctual": {"light": 1}}},
    {"name": "Spot node", "extensions": {"KHR_lights_punctual": {"light": 2}}},
    {"name": "Sun node", "extensions": {"KHR_lights_punctual": {"light": 3}}},
    {"name": "Second key", "translation": [0.5, 1.75, 1.5], "extensions": {"KHR_lights_punctual": {"light": 0}}}
  ],
  "extensionsUsed": ["KHR_lights_punctual"],
  "extensions": {"KHR_lights_punctual": {"lights": [
    {"name": "Key", "type": "point", "color": [1, 0.5, 0.25], "intensity": 80},
    {"type": "point", "intensity": 20},
    {"name": "Stage", "type": "spot", "intensity": 5, "spot": {}},
    {"name": "Sun", "type": "directional"},
    {"name": "Spare", "type": "point"}
  ]}}
}
"""

@Test func explicitRingReproducesBuiltInLamps() throws {
    let room = try BakeScene(Project())
    let queries = try Array(room.patches().prefix(96))
    for count in [1,2,5] {
        let builtIn = try CPUReference.sample(room,queries,rays:16,layers:count)
        let p = try ringProject(count)
        #expect(p.version == 4 && Int(p["layers"]) == count)
        let explicit = try CPUReference.sample(BakeScene(p),queries,rays:16,layers:count)
        #expect(builtIn.count == explicit.count)
        #expect(builtIn.contains { $0 > 0.001 })
        #expect(peak(builtIn,explicit) < 0.00001)
    }
}

@Test func groupedLightsSumAndSplitKeepsTheMix() throws {
    let queries = try Array(BakeScene(Project()).patches().prefix(96))
    let single = try ringProject(5)
    var grouped = try ringProject(5,layers:2)
    #expect(grouped.lights?.map(\.layer) == [0,0,0,1,1])
    #expect(grouped.lightIndices(inLayer:1) == [3,4])
    grouped["lamp1"] = 0.6
    let perLight = try CPUReference.sample(BakeScene(single),queries,rays:16,layers:5)
    let before = try CPUReference.sample(BakeScene(grouped),queries,rays:16,layers:2)
    for row in queries.indices {
        var first = V3.zero
        for k in 0...2 { first += CPUReference.layer(perLight,row:row,count:5,light:k) }
        let second = CPUReference.layer(perLight,row:row,count:5,light:3)+CPUReference.layer(perLight,row:row,count:5,light:4)
        #expect(simd_distance(first,CPUReference.layer(before,row:row,count:2,light:0)) < 0.00001)
        #expect(simd_distance(second,CPUReference.layer(before,row:row,count:2,light:1)) < 0.00001)
    }

    let saved = grouped
    let created = try grouped.splitLayer(1,moving:[3],name:"Back lamp")
    #expect(created == 2 && Int(grouped["layers"]) == 3)
    #expect(grouped.lights?.map(\.layer) == [0,0,0,2,1])
    #expect(Engine.gains(grouped) == [Engine.gains(saved)[0],0.6,0.6])
    #expect(grouped.layerTitle(2) == "Back lamp" && grouped.layerTitle(0) == "Lamp 1")
    #expect(try Project.read(grouped.encoded()) == grouped)
    let after = try CPUReference.sample(BakeScene(grouped),queries,rays:16,layers:3)
    for row in queries.indices {
        let old = CPUReference.mixed(before,row:row,gains:Engine.gains(saved))
        let new = CPUReference.mixed(after,row:row,gains:Engine.gains(grouped))
        #expect(simd_distance(old,new) < 0.00001)
        #expect(CPUReference.layer(before,row:row,count:2,light:0) == CPUReference.layer(after,row:row,count:3,light:0))
    }

    var rejected = saved
    #expect(throws: StudioError.self) { try rejected.splitLayer(1,moving:[3,4]) }
    #expect(throws: StudioError.self) { try rejected.splitLayer(1,moving:[2,3]) }
    #expect(throws: StudioError.self) { try rejected.splitLayer(1,moving:[]) }
    #expect(throws: StudioError.self) { try rejected.splitLayer(1,moving:[3,3]) }
    #expect(throws: StudioError.self) { try rejected.splitLayer(1,moving:[0]) }
    #expect(throws: StudioError.self) { try rejected.splitLayer(2,moving:[3]) }
    #expect(throws: StudioError.self) { try rejected.splitLayer(1,moving:[3],name:"Lamp 1") }
    #expect(rejected == saved)
    var builtIn = Project()
    #expect(throws: StudioError.self) { try builtIn.splitLayer(0,moving:[0]) }
    var full = try ringProject(40)
    #expect(Int(full["layers"]) == 32 && full.lightIndices(inLayer:0).count == 2)
    #expect(throws: StudioError.self) { try full.splitLayer(0,moving:[0]) }
}

@Test func lightRigValidationAndProjectVersion() throws {
    var p = try ringProject(3)
    let rig = try #require(p.lights)
    #expect(p.version == 4)
    let text = String(decoding:try p.encoded(),as:UTF8.self)
    #expect(throws: StudioError.self) {
        try Project.read(Data(text.replacingOccurrences(of:"\"version\" : 4",with:"\"version\" : 3").utf8))
    }
    func rejects(_ change: (inout [SceneLight]) -> Void) {
        var copy = p, lights = rig
        change(&lights)
        copy.lights = lights
        #expect(throws: StudioError.self) { try copy.encoded() }
    }
    rejects { $0[1].layer = 0 }
    rejects { $0[1].layer = 3 }
    rejects { $0[1].name = $0[0].name }
    rejects { $0[1].name = " " }
    rejects { $0[1].name = String(repeating:"n",count:64) }
    rejects { $0[1].color = .zero }
    rejects { $0[1].color = [1,-0.1,1] }
    rejects { $0[1].color = [1,.infinity,1] }
    rejects { $0[1].positionMeters.x = .nan }
    rejects { $0.removeAll() }
    var distant = p
    distant.lights?[0].positionMeters = [80,1,1]
    #expect(throws: StudioError.self) { try BakeScene(distant) }
    #expect(throws: StudioError.self) { try p.setLights(rig,layers:4) }
    #expect(throws: StudioError.self) { try p.setLights(rig,layers:0) }
    #expect(throws: StudioError.self) { try p.setLights([]) }
    #expect(throws: StudioError.self) { try LayerStudy.run(p) }
    #expect(throws: StudioError.self) { try DoorBake(p) }

    p["lamp2"] = 0.4
    try p.renameLayer(2,to:"Window")
    let reset = p.resettingControls()
    #expect(Int(reset["layers"]) == 3 && reset.values["lamp2"] == nil && reset.layerNames == ["lamp2":"Window"])
    #expect(try Project.read(reset.encoded()) == reset)
    p.removeLights()
    #expect(p.version == 1 && p.layerTitle(0) == "Lamp 1" && p.layerTitle(2) == "Window")
    #expect(try Project.read(p.encoded()) == p)
}

@Test func customLayerNamesPersistWithoutChangingTheProjectVersion() throws {
    var p = Project()
    let original = try p.encoded()
    try p.renameLayer(0,to:"  Desk lamp ")
    try p.renameLayer(1,to:"Fenêtre 窓")
    #expect(p.version == 1 && p.layerTitle(0) == "Desk lamp" && p.assignedLayerName(1) == "Fenêtre 窓")
    let saved = try p.encoded()
    #expect(try Project.read(saved) == p)
    // A reader without this field sees the same values it always did.
    let json = try #require(JSONSerialization.jsonObject(with:saved) as? [String:Any])
    var legacy = json
    legacy.removeValue(forKey:"layerNames")
    let plain = try #require(JSONSerialization.jsonObject(with:original) as? [String:Any])
    #expect(NSDictionary(dictionary:legacy).isEqual(to:plain))

    #expect(throws: StudioError.self) { try p.renameLayer(1,to:"Desk lamp") }
    #expect(throws: StudioError.self) { try p.renameLayer(1,to:"Lamp 1\u{7}") }
    #expect(throws: StudioError.self) { try p.renameLayer(1,to:String(repeating:"é",count:32)) }
    #expect(throws: StudioError.self) { try p.renameLayer(2,to:"Missing") }
    #expect(try p.encoded() == saved)
    for bad in ["lamp2","lamp01","lamp-1","layer0"] {
        var copy = p
        copy.layerNames?[bad] = "Other"
        #expect(throws: StudioError.self) { try copy.encoded() }
    }
    var clash = Project()
    #expect(throws: StudioError.self) { try clash.renameLayer(0,to:"Lamp 2") }
    #expect(clash == Project())
    p["layers"] = 1
    #expect(p.layerNames == ["lamp0":"Desk lamp"])
    try p.renameLayer(0,to:"")
    p["layers"] = 2
    #expect(p.layerNames == nil)
    #expect(try p.encoded() == original)
    var wide = Project()
    wide["layers"] = 9
    try wide.renameLayer(8,to:"Ninth")
    #expect(wide.resettingControls() == Project())
}

@Test func layerNameSidecarRoundTripsAndLeavesFieldBytesAlone() throws {
    var named = try ringProject(4,layers:2)
    let plain = named
    try named.renameLayer(0,to:"Entrance")
    let names = try LightNames(named)
    #expect(names.names == ["Entrance","Lamp 2"])
    #expect(names.layers[0].lights == ["Ring 1","Ring 2"])
    let data = try names.encoded()
    #expect(try LightNames(data) == names)
    #expect(try LightNames(data).encoded() == data)
    try names.validate(layerCount:2)
    #expect(throws: StudioError.self) { try names.validate(layerCount:3) }
    #expect(try LightNames(Project()).names == ["Lamp 1","Lamp 2"])

    // Names never reach the trainer, so a v1 or v2 field reader is unaffected.
    let scene = try BakeScene(named)
    let rows = try CPUReference.sample(scene,Array(scene.patches().prefix(120)),rays:8,layers:2)
    let field = try Field(scene:scene,rows:rows,side:4,layers:2,epochs:1)
    #expect(try Field(scene:BakeScene(plain),rows:rows,side:4,layers:2,epochs:1).bytes == field.bytes)
    #expect(field.bytes[4] == 1 && field.layers == 2)
    try names.validate(layerCount:field.layers)

    let text = String(decoding:data,as:UTF8.self)
    for (old,new) in [("neurallight.names","neurallight.curves"),("\"schemaVersion\" : 1","\"schemaVersion\" : 2"),
                      ("lamp1","lamp2"),("Lamp 2","Entrance"),("Ring 2","Ring 1"),("Entrance","")] {
        #expect(text.contains(old))
        #expect(throws: StudioError.self) { try LightNames(Data(text.replacingOccurrences(of:old,with:new).utf8)) }
    }
    #expect(throws: StudioError.self) { try LightNames(Data(count:(1<<20)+1)) }

    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
    defer { try? FileManager.default.removeItem(at:dir) }
    let target = dir.appendingPathComponent("Room.nlight")
    #expect(try LightNames.writeSidecar(for:Project(),beside:target) == nil)
    #expect(try FileManager.default.contentsOfDirectory(atPath:dir.path).isEmpty)
    let written = try #require(try LightNames.writeSidecar(for:named,beside:target))
    #expect(written.lastPathComponent == "Room.nlightnames")
    #expect(try Data(contentsOf:written) == data)
    #expect(throws: StudioError.self) {
        try LightNames.writeSidecar(for:named,beside:dir.appendingPathComponent("Room.nlightnames"))
    }
}

@Test func punctualLightImportPlacesPointLightsAndReportsTheRest() throws {
    let found = try Project.sceneLights(gltf:Data(punctual.utf8))
    #expect(found.lights.map(\.name) == ["Key","Fill node","Key 2"])
    #expect(found.lights[0].positionMeters == [1.5,1,1])
    #expect(found.lights[1].positionMeters == [0.5,1.5,1.25])
    #expect(found.lights[2].positionMeters == [0.5,1.75,1.5])
    #expect(found.lights[0].color == [1,0.5,0.25] && found.lights[1].color == [0.25,0.25,0.25])
    #expect(found.skipped == ["Stage (spot)","Sun (directional)","Spare (not placed in the default scene)"])
    var p = Project()
    try p.setLights(found.lights)
    #expect(Int(p["layers"]) == 3 && p.layerTitle(1) == "Fill node" && p.version == 4)
    #expect(try Project.read(p.encoded()) == p)

    for (old,new) in [("\"version\": \"2.0\"","\"version\": \"1.0\""),("{\"light\": 1}","{\"light\": 9}"),
                      ("\"children\": [1, 2, 3]","\"children\": [1, 2, 3, 0]"),("\"intensity\": 20","\"intensity\": -1"),
                      ("\"color\": [1, 0.5, 0.25]","\"color\": [1, 0.5]")] {
        #expect(punctual.contains(old))
        #expect(throws: StudioError.self) {
            try Project.sceneLights(gltf:Data(punctual.replacingOccurrences(of:old,with:new).utf8))
        }
    }
    #expect(throws: StudioError.self) {
        try Project.sceneLights(gltf:Data(punctual.replacingOccurrences(of:"\"point\"",with:"\"spot\"").utf8))
    }
    let examples = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Examples")
    #expect(throws: StudioError.self) {
        try Project.sceneLights(gltf:Data(contentsOf:examples.appendingPathComponent("Shutters.gltf")))
    }
    let example = try Project.sceneLights(gltf:Data(contentsOf:examples.appendingPathComponent("Lights.gltf")))
    #expect(example.lights.map(\.name) == ["Desk lamp","Window","Corner"] && example.skipped == ["Stage (spot)"])
    #expect(example.lights[1].color == [0.57,0.81,1] && example.lights[2].positionMeters == [1.5,1.2,1.6])
    var room = Project()
    try room.setLights(example.lights,layers:2)
    #expect(room.lights?.map(\.layer) == [0,0,1])
}

@Test func lightCommandsWriteNewProjectsAndCanBeUndone() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
    defer { try? FileManager.default.removeItem(at:dir) }
    func file(_ name: String) -> String { dir.appendingPathComponent(name).path }
    let initial = try Project().encoded()
    var history = try HistoryTimeline(data:initial,tool:Studio.cli)
    history.enable()
    try history.encoded().write(to:URL(fileURLWithPath:file("Start.nlightproject")))
    try Data(punctual.utf8).write(to:URL(fileURLWithPath:file("Rig.gltf")))

    let listing = try Engine.run(["lights",file("Start.nlightproject"),"--from",file("Rig.gltf"),
                                  "--out",file("Rig.nlightproject"),"--layers","2"])
    #expect(listing.contains("Stage (spot)"))
    _ = try Engine.run(["layer-name",file("Rig.nlightproject"),"lamp0","Front","--out",file("Named.nlightproject")])
    let split = ["layer-split",file("Named.nlightproject"),"lamp0","--lights","1","--out",file("Split.nlightproject"),"--name","Fill"]
    _ = try Engine.run(split)
    #expect(throws: (any Error).self) { try Engine.run(split) }

    var after = try HistoryTimeline(data:Data(contentsOf:URL(fileURLWithPath:file("Split.nlightproject"))),tool:Studio.cli)
    #expect(after.projectId == history.projectId && after.cursor == 3)
    let p = try Project.read(after.current)
    #expect(p.lights?.map(\.layer) == [0,2,1])
    #expect((0..<3).map(p.layerTitle) == ["Front","Key 2","Fill"])
    try after.undo()
    let named = try Project.read(after.current)
    #expect(named.lights?.map(\.layer) == [0,0,1] && named.layerNames == ["lamp0":"Front"])
    try after.undo()
    try after.undo()
    #expect(after.current == initial)

    _ = try Engine.run(["names",file("Split.nlightproject"),"--out",file("Split.nlightnames")])
    #expect(try Engine.run(["inspect",file("Split.nlightnames")]) ==
            "Layer names v1 · 3 layers\nlamp0\tFront\tKey\nlamp1\tKey 2\tKey 2\nlamp2\tFill\tFill node")
    #expect(try Engine.run(["lights",file("Split.nlightproject")]).contains("\"id\" : \"lamp2\""))
    _ = try Engine.run(["lights",file("Split.nlightproject"),"--clear","--out",file("Ring.nlightproject")])
    let ring = try Project.read(Data(contentsOf:URL(fileURLWithPath:file("Ring.nlightproject"))))
    #expect(ring.lights == nil && Int(ring["layers"]) == 3)
    for bad in [["layer-split",file("Split.nlightproject"),"lamp0","--lights","0","--out",file("A.nlightproject")],
                ["layer-split",file("Named.nlightproject"),"lamp0","--lights","x","--out",file("B.nlightproject")],
                ["layer-name",file("Named.nlightproject"),"lamp7","Far","--out",file("C.nlightproject")],
                ["lights",file("Start.nlightproject"),"--clear","--out",file("D.nlightproject")],
                ["lights",file("Start.nlightproject"),"--from",file("Rig.gltf"),"--out",file("E.json")],
                ["names",file("Split.nlightproject"),"--out",file("F.json")]] {
        #expect(throws: (any Error).self) { try Engine.run(bad) }
        #expect(!FileManager.default.fileExists(atPath:bad[bad.count-1]))
    }
}

@Test func explicitLightsMatchOnCPUAndMetal() throws {
    let p = try ringProject(7,layers:3)
    let scene = try BakeScene(p)
    let queries = try Array(scene.patches().prefix(128))
    let cpu = try CPUReference.sample(scene,queries,rays:16,layers:3)
    let gpu = try Sampler.run(scene,queries,rays:16,layers:3,batchLimit:23)
    #expect(cpu.count == gpu.count && cpu.contains { $0 > 0.001 })
    #expect(peak(cpu,gpu) < 0.0001)
    let builtIn = try Sampler.run(BakeScene(Project()),queries,rays:16,layers:7)
    let ring = try Sampler.run(BakeScene(ringProject(7)),queries,rays:16,layers:7)
    #expect(peak(builtIn,ring) < 0.0001)
    print("Explicit lights CPU / Metal · peak \(peak(cpu,gpu)) · ring \(peak(builtIn,ring))")
}

@Test func exportWritesLayerNamesBesideTheFieldOnMetal() throws {
    var p = Project()
    p["level"] = 2
    p["epochs"] = 1
    p["rays"] = 8
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
    defer { try? FileManager.default.removeItem(at:dir) }
    let plain = dir.appendingPathComponent("Plain.nlight"), named = dir.appendingPathComponent("Named.nlight")
    try Engine.export(p,to:plain)
    #expect(try FileManager.default.contentsOfDirectory(atPath:dir.path) == ["Plain.nlight"])
    try p.renameLayer(1,to:"Window")
    try Engine.export(p,to:named)
    #expect(try Data(contentsOf:plain) == Data(contentsOf:named))
    let names = try LightNames(Data(contentsOf:dir.appendingPathComponent("Named.nlightnames")))
    #expect(names.names == ["Lamp 1","Window"])
    try names.validate(layerCount:Field(Data(contentsOf:named)).layers)
}

@Test func geometryStatesBakeWithLayerNamesAndExplicitLights() throws {
    let root = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    var p = try Project.read(Data(contentsOf:root.appendingPathComponent("Examples/Shutters.nlightproject")))
    p["rays"] = 8
    p["epochs"] = 1
    p["level"] = 2
    let plain = try GeometryBake(p,study:false)
    #expect(plain.layerNameBytes == nil)
    var named = p
    try named.renameLayer(0,to:"Hall")
    let labelled = try GeometryBake(named,study:false)
    #expect(labelled.bytes == plain.bytes)
    #expect(try labelled.layerNameBytes == LightNames(named).encoded())

    let scene = try BakeScene(p)
    var lit = p
    try lit.setLights([[0.3,0.85,0.4],[0.7,0.8,0.6],[0.5,0.9,0.5]].enumerated().map { i,q in
        SceneLight(name:"Fixture \(i+1)",positionMeters:scene.origin+V3(q[0],q[1],q[2])*scene.extent,color:[1,0.8,0.6])
    },layers:2)
    #expect(lit.version == 4 && lit.stateGroups == p.stateGroups)
    #expect(try Project.read(lit.encoded()) == lit)
    let rig = try GeometryBake(lit,study:false)
    let state = try StateField(rig.bytes)
    #expect(rig.bytes[4] == 3 && state.names == plain.endpointNames && rig.bytes != plain.bytes)
    #expect(try LightNames(#require(rig.layerNameBytes)).layers.map(\.lights) == [["Fixture 1","Fixture 2"],["Fixture 3"]])
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    try rig.export(to:folder)
    #expect(try Data(contentsOf:folder.appendingPathComponent("States.nlightnames")) == rig.layerNameBytes)
    #expect(try Data(contentsOf:folder.appendingPathComponent("States.nlight")) == rig.bytes)
}
