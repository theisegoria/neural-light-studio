import Darwin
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

@Test func implicitNamesPreserveConflictsBeforeBaking() throws {
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
    try fm.createDirectory(at:folder,withIntermediateDirectories:false)
    defer { try? fm.removeItem(at:folder) }
    let target = file("Room.nlight")
    let existing = Data("previous field".utf8)
    try existing.write(to:target)
    var project = Project()
    try project.renameLayer(0,to:"Sun")
    let names = try #require(try LightNames.writeSidecar(for:project,beside:target))
    let bytes = try Data(contentsOf:names)
    #expect(try LightNames.prepareSidecar(for:project,beside:target)?.bytes == nil)
    #expect(try LightNames.writeSidecar(for:project,beside:target) == names)
    try project.renameLayer(0,to:"Moon")
    for url in [target,names,file("Test.NLIGHTNAMES"),file("Source.nlightproject")] {
        #expect(throws:StudioError.self) { try Engine.export(project,to:url) }
    }
    #expect(try Data(contentsOf:names) == bytes)
    #expect(try Data(contentsOf:target) == existing)
    #expect(!fm.fileExists(atPath:file("Source.nlightproject").path))
    #expect(!fm.fileExists(atPath:file("Test.NLIGHTNAMES").path))
}

@Test func plainFieldRejectsStaleLabelsAndRigMembershipWithTheSameLayerCount() throws {
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at:folder,withIntermediateDirectories:false)
    defer { try? fm.removeItem(at:folder) }
    let target = folder.appendingPathComponent("Room.nlight")
    let prior = Data("previous field".utf8)
    try prior.write(to:target)
    let plain = Project(), names = LightNames.sidecar(for:target)
    #expect(try LightNames.writeSidecar(for:plain,beside:target) == nil)
    #expect(!fm.fileExists(atPath:names.path))

    var named = plain
    try named.renameLayer(0,to:"Window")
    let rig = try ringProject(4,layers:2)
    let defaults = try LightNames(plain)
    // These labels are identical to the defaults, but the rig groups four
    // explicit lights into two layers. A host would show the wrong members.
    #expect(try LightNames(rig).names == defaults.names)
    for previous in [named,rig] {
        let stale = try LightNames(previous)
        try stale.validate(layerCount:defaults.layers.count)
        let bytes = try stale.encoded()
        try bytes.write(to:names)
        #expect(throws:StudioError.self) { try LightNames.prepareSidecar(for:plain,beside:target) }
        #expect(try Data(contentsOf:names) == bytes)
        #expect(try Data(contentsOf:target) == prior)
    }
    let identical = try defaults.encoded()
    try identical.write(to:names)
    #expect(try LightNames.writeSidecar(for:plain,beside:target) == nil)
    #expect(try Data(contentsOf:names) == identical)
    let alias = folder.appendingPathComponent("Other.nlightnames")
    try fm.linkItem(at:names,to:alias)
    #expect(throws:StudioError.self) { try LightNames.prepareSidecar(for:plain,beside:target) }
    #expect(try Data(contentsOf:alias) == identical)
}

@Test(arguments: [false, true])
func fieldExportPreservesBothFilesWhenNamesArriveDuringBake(custom: Bool) throws {
    let fm = FileManager.default, folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: folder) }
    let field = folder.appendingPathComponent("Room.nlight"), names = LightNames.sidecar(for: field)
    let previous = Data("existing field".utf8)
    try previous.write(to: field)
    var project = Project(), competitor = Project()
    if custom { try project.renameLayer(0, to: "Sun") }
    try competitor.renameLayer(0, to: "Moon")
    let other = try LightNames(competitor).encoded()
    #expect(throws: StudioError.self) {
        try Engine.exportField(project, to: field) {
            // Another export wins the destination while the field is baking.
            try other.write(to: names, options: .withoutOverwriting)
            return Data("new field".utf8)
        }
    }
    #expect(try Data(contentsOf: field) == previous)
    #expect(try Data(contentsOf: names) == other)
    #expect(try fm.contentsOfDirectory(atPath: folder.path).sorted() == ["Room.nlight", "Room.nlightnames"])
}

@Test(arguments: [false, true], [false, true])
func fieldExportKeepsTheNewerBakeEvenWithMatchingNames(existing: Bool, custom: Bool) throws {
    let fm = FileManager.default, folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: folder) }
    let field = folder.appendingPathComponent("Room.nlight"), names = LightNames.sidecar(for: field)
    let winner = Data("winner".utf8)
    if existing { try Data("before".utf8).write(to: field) }
    var project = Project()
    if custom { try project.renameLayer(0, to: "Sun") }
    #expect(throws: StudioError.self) {
        try Engine.exportField(project, to: field) {
            // A second window finishes first. Both exports use the same rig.
            try Engine.exportField(project, to: field) { winner }
            return Data("stale!".utf8)
        }
    }
    #expect(try Data(contentsOf: field) == winner)
    #expect(fm.fileExists(atPath: names.path) == custom)
    if custom { #expect(try Data(contentsOf: names) == LightNames(project).encoded()) }
    #expect(try fm.contentsOfDirectory(atPath: folder.path).count == (custom ? 2 : 1))
}

@Test func fieldExportKeepsInPlaceEditsAndRespectsDeletionDuringBake() throws {
    let fm = FileManager.default, folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: folder) }
    let field = folder.appendingPathComponent("Room.nlight")
    var project = Project()
    try project.renameLayer(0, to: "Sun")
    try Data("before".utf8).write(to: field)
    let edited = Data("edited".utf8)
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    try fm.setAttributes([.modificationDate: date], ofItemAtPath: field.path)
    #expect(throws: StudioError.self) {
        try Engine.exportField(project, to: field) {
            let file = try FileHandle(forWritingTo: field)
            try file.write(contentsOf: edited)
            try file.close()
            try fm.setAttributes([.modificationDate: date], ofItemAtPath: field.path)
            return Data("stale!".utf8)
        }
    }
    #expect(try Data(contentsOf: field) == edited)
    #expect(try fm.contentsOfDirectory(atPath: folder.path) == ["Room.nlight"])
    #expect(throws: StudioError.self) {
        try Engine.exportField(project, to: field) {
            try fm.removeItem(at: field)
            return Data("stale!".utf8)
        }
    }
    #expect(try fm.contentsOfDirectory(atPath: folder.path).isEmpty)
}

@Test func fieldExportRejectsLinkedOutputsBeforeBaking() throws {
    let fm = FileManager.default, folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: folder) }
    let source = folder.appendingPathComponent("Original.nlight"), field = folder.appendingPathComponent("Room.nlight")
    let saved = Data("original".utf8)
    var baked = false
    try fm.createSymbolicLink(at: field, withDestinationURL: source)
    #expect(throws: StudioError.self) { try Engine.exportField(Project(), to: field) { baked = true; return Data() } }
    try saved.write(to: source)
    #expect(throws: StudioError.self) { try Engine.exportField(Project(), to: field) { baked = true; return Data() } }
    try fm.removeItem(at: field)
    try fm.linkItem(at: source, to: field)
    #expect(throws: StudioError.self) { try Engine.exportField(Project(), to: field) { baked = true; return Data() } }
    #expect(!baked)
    #expect(try Data(contentsOf: source) == saved)
    #expect(try Data(contentsOf: field) == saved)
}

@Test func fieldExportRollsBackOnlyNewNamesIfTheFinalRenameFails() throws {
    let fm = FileManager.default, folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let field = folder.appendingPathComponent("Blocked.nlight"), names = LightNames.sidecar(for: field)
    try fm.createDirectory(at: field, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: folder) }
    let sentinel = field.appendingPathComponent("Keep")
    let previous = Data("existing data".utf8)
    try previous.write(to: sentinel)
    var project = Project()
    try project.renameLayer(0, to: "North")
    let labels = try LightNames(project).encoded()
    for existing in [false, true] {
        if existing { try labels.write(to: names, options: .withoutOverwriting) }
        #expect(throws: POSIXError.self) {
            try Engine.exportField(project, to: field) { Data("new field".utf8) }
        }
        // Directories now fail preflight. Exercise the separate failure that
        // can occur after new names have actually reached the destination.
        #expect(throws: POSIXError.self) {
            try Engine.publishWithNames(for: project, beside: field, staging: folder) {
                #expect(try Data(contentsOf: names) == labels)
                throw POSIXError(.EISDIR)
            }
        }
        #expect(try Data(contentsOf: sentinel) == previous)
        #expect(fm.fileExists(atPath: names.path) == existing)
        if existing { #expect(try Data(contentsOf: names) == labels) }
        #expect(try fm.contentsOfDirectory(atPath: folder.path).count == (existing ? 2 : 1))
    }
}

@Test func fieldExportRespectsAnotherPublishersDirectoryReservation() throws {
    let fm = FileManager.default, folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at:folder, withIntermediateDirectories:false)
    defer { try? fm.removeItem(at:folder) }
    let field = folder.appendingPathComponent("Shared.nlight"), names = LightNames.sidecar(for:field)
    var project = Project()
    try project.renameLayer(0, to:"North")
    let lock = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    try #require(lock >= 0)
    defer { close(lock) }
    try #require(flock(lock, LOCK_EX | LOCK_NB) == 0)
    // A second publisher may see the first one's names file before its
    // final field rename. It must not adopt the uncommitted names.
    let labels = try LightNames(project).encoded()
    try labels.write(to:names)
    #expect(throws:StudioError.self) { try Engine.exportField(project,to:field) { Data([1]) } }
    #expect(!fm.fileExists(atPath:field.path))
    #expect(try Data(contentsOf:names) == labels)
    try #require(flock(lock, LOCK_UN) == 0)
    try Engine.exportField(project,to:field) { Data([2]) }
    #expect(try Data(contentsOf:field) == Data([2]))
    #expect(try fm.contentsOfDirectory(atPath:folder.path).count == 2)
}

@Test func fieldExportPublishesMatchingNamesAndSupportsExistingFields() throws {
    let fm = FileManager.default, folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: folder) }
    let field = folder.appendingPathComponent("Room.nlight"), names = LightNames.sidecar(for: field)
    var project = Project()
    try Engine.exportField(project, to: field) { Data([1]) }
    #expect(try Data(contentsOf: field) == Data([1]))
    #expect(!fm.fileExists(atPath: names.path))
    try project.renameLayer(1, to: "North")
    for value: UInt8 in [2, 3] {
        try Engine.exportField(project, to: field) { Data([value]) }
        #expect(try Data(contentsOf: field) == Data([value]))
        #expect(try Data(contentsOf: names) == LightNames(project).encoded())
    }
    #expect(try fm.contentsOfDirectory(atPath: folder.path).sorted() == ["Room.nlight", "Room.nlightnames"])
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
    #expect(found.lights.map(\.name) == ["Key","Fill node","Stage","Sun","Key 2"])
    #expect(found.lights.map(\.kind) == [nil,nil,.spot,.directional,nil])
    #expect(found.lights[0].positionMeters == [1.5,1,1])
    #expect(found.lights[1].positionMeters == [0.5,1.5,1.25])
    #expect(found.lights[4].positionMeters == [0.5,1.75,1.5])
    #expect(found.lights[0].color == [1,0.5,0.25] && found.lights[1].color == [0.25,0.25,0.25])
    // A light points along its node's −Z axis. The cone defaults are 0 and π/4.
    let stage = found.lights[2], sun = found.lights[3]
    #expect(stage.positionMeters == [1,0,1] && stage.direction == [0,0,-1])
    #expect(stage.innerConeAngle == 0 && stage.outerConeAngle == .pi/4 && stage.color == V3(repeating:5.0/80))
    // Lux and candela are scaled separately, so the only directional light keeps its colour.
    #expect(sun.direction == [0,0,-1] && sun.color == [1,1,1] && sun.innerConeAngle == nil)
    #expect(found.lights[0].direction == nil && found.lights[0].outerConeAngle == nil)
    #expect(found.skipped == ["Spare (not placed in the default scene)"])
    var p = Project()
    try p.setLights(found.lights)
    #expect(Int(p["layers"]) == 5 && p.layerTitle(1) == "Fill node" && p.version == 5)
    #expect(try Project.read(p.encoded()) == p)
    var points = Project()
    try points.setLights(found.lights.filter { $0.kind == nil })
    #expect(points.version == 4)

    let turned = punctual
        .replacingOccurrences(of:"{\"name\": \"Spot node\",",with:"{\"name\": \"Spot node\", \"rotation\": [-0.70710678, 0, 0, 0.70710678],")
        .replacingOccurrences(of:"\"spot\": {}",with:"\"spot\": {\"innerConeAngle\": 0.25, \"outerConeAngle\": 0.5}")
        .replacingOccurrences(of:"\"type\": \"directional\"",with:"\"type\": \"directional\", \"intensity\": 4")
        .replacingOccurrences(of:"\"name\": \"Spare\", \"type\": \"point\"",with:"\"name\": \"Spare\", \"type\": \"area\"")
        .replacingOccurrences(of:"\"nodes\": [0, 4, 5]",with:"\"nodes\": [0, 4, 5, 6]")
        .replacingOccurrences(of:"\"extensions\": {\"KHR_lights_punctual\": {\"light\": 0}}}\n  ],",
                              with:"\"extensions\": {\"KHR_lights_punctual\": {\"light\": 0}}},\n    {\"name\": \"Panel\", \"extensions\": {\"KHR_lights_punctual\": {\"light\": 4}}}\n  ],")
    let aimed = try Project.sceneLights(gltf:Data(turned.utf8))
    #expect(aimed.skipped == ["Spare (area)"] && aimed.lights.count == 5)
    #expect(simd_distance(try #require(aimed.lights[2].direction),[0,-1,0]) < 0.00001)
    #expect(aimed.lights[2].innerConeAngle == 0.25 && aimed.lights[2].outerConeAngle == 0.5)
    #expect(aimed.lights[3].color == [1,1,1] && aimed.lights[2].color == V3(repeating:5.0/80))

    for (old,new) in [("\"version\": \"2.0\"","\"version\": \"1.0\""),("{\"light\": 1}","{\"light\": 9}"),
                      ("\"children\": [1, 2, 3]","\"children\": [1, 2, 3, 0]"),("\"intensity\": 20","\"intensity\": -1"),
                      ("\"color\": [1, 0.5, 0.25]","\"color\": [1, 0.5]"),
                      ("\"spot\": {}","\"spot\": {\"innerConeAngle\": 0.6, \"outerConeAngle\": 0.5}"),
                      ("\"spot\": {}","\"spot\": {\"outerConeAngle\": 1.6}"),
                      ("\"spot\": {}","\"spot\": {\"innerConeAngle\": -0.1}"),
                      ("{\"name\": \"Spot node\",","{\"name\": \"Spot node\", \"scale\": [1, 1, 0],")] {
        #expect(punctual.contains(old))
        #expect(throws: StudioError.self) {
            try Project.sceneLights(gltf:Data(punctual.replacingOccurrences(of:old,with:new).utf8))
        }
    }
    #expect(throws: StudioError.self) {
        try Project.sceneLights(gltf:Data(punctual.replacingOccurrences(of:"\"type\": \"",with:"\"type\": \"x").utf8))
    }
    let examples = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Examples")
    #expect(throws: StudioError.self) {
        try Project.sceneLights(gltf:Data(contentsOf:examples.appendingPathComponent("Shutters.gltf")))
    }
    let example = try Project.sceneLights(gltf:Data(contentsOf:examples.appendingPathComponent("Lights.gltf")))
    #expect(example.lights.map(\.name) == ["Desk lamp","Window","Corner","Stage"] && example.skipped.isEmpty)
    #expect(example.lights[1].color == [0.57,0.81,1] && example.lights[2].positionMeters == [1.5,1.2,1.6])
    #expect(example.lights[3].kind == .spot && example.lights[3].color == V3(repeating:0.8))
    #expect(simd_distance(try #require(example.lights[3].direction),[0,-1,0]) < 0.00001)
    var room = Project()
    try room.setLights(example.lights,layers:2)
    #expect(room.lights?.map(\.layer) == [0,0,1,1] && room.version == 5)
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
    #expect(listing.contains("\"kind\" : \"spot\"") && listing.contains("\"kind\" : \"directional\""))
    _ = try Engine.run(["layer-name",file("Rig.nlightproject"),"lamp0","Front","--out",file("Named.nlightproject")])
    let split = ["layer-split",file("Named.nlightproject"),"lamp0","--lights","1","--out",file("Split.nlightproject"),"--name","Fill"]
    _ = try Engine.run(split)
    #expect(throws: (any Error).self) { try Engine.run(split) }

    var after = try HistoryTimeline(data:Data(contentsOf:URL(fileURLWithPath:file("Split.nlightproject"))),tool:Studio.cli)
    #expect(after.projectId == history.projectId && after.cursor == 3)
    let p = try Project.read(after.current)
    #expect(p.lights?.map(\.layer) == [0,2,0,1,1] && p.version == 5)
    #expect((0..<3).map(p.layerTitle) == ["Front","Lamp 2","Fill"])
    try after.undo()
    let named = try Project.read(after.current)
    #expect(named.lights?.map(\.layer) == [0,0,0,1,1] && named.layerNames == ["lamp0":"Front"])
    try after.undo()
    try after.undo()
    #expect(after.current == initial)

    _ = try Engine.run(["names",file("Split.nlightproject"),"--out",file("Split.nlightnames")])
    #expect(try Engine.run(["inspect",file("Split.nlightnames")]) ==
            "Layer names v1 · 3 layers\nlamp0\tFront\tKey, Stage\nlamp1\tLamp 2\tSun, Key 2\nlamp2\tFill\tFill node")
    #expect(try Engine.run(["lights",file("Split.nlightproject")]).contains("\"id\" : \"lamp2\""))
    _ = try Engine.run(["lights",file("Split.nlightproject"),"--clear","--out",file("Ring.nlightproject")])
    let ring = try Project.read(Data(contentsOf:URL(fileURLWithPath:file("Ring.nlightproject"))))
    #expect(ring.lights == nil && Int(ring["layers"]) == 3)
    for bad in [["layer-split",file("Split.nlightproject"),"lamp0","--lights","0,2","--out",file("A.nlightproject")],
                ["layer-split",file("Named.nlightproject"),"lamp0","--lights","x","--out",file("B.nlightproject")],
                ["layer-name",file("Named.nlightproject"),"lamp7","Far","--out",file("C.nlightproject")],
                ["lights",file("Start.nlightproject"),"--clear","--out",file("D.nlightproject")],
                ["lights",file("Start.nlightproject"),"--from",file("Rig.gltf"),"--out",file("E.json")],
                ["names",file("Split.nlightproject"),"--out",file("F.json")]] {
        #expect(throws: (any Error).self) { try Engine.run(bad) }
        #expect(!FileManager.default.fileExists(atPath:bad[bad.count-1]))
    }
}

@Test func mergeIsTheInverseOfSplitAndKeepsTheMix() throws {
    let room = try BakeScene(Project())
    let queries = try spreadQueries(room)
    func mix(_ p: Project) throws -> [V3] {
        let gains = Engine.gains(p)
        let rows = try CPUReference.sample(BakeScene(p),queries,rays:16,layers:gains.count)
        return queries.indices.map { CPUReference.mixed(rows,row:$0,gains:gains) }
    }
    func worst(_ a: [V3], _ b: [V3]) -> Float { zip(a,b).map { simd_distance($0,$1) }.max() ?? 1 }

    // Split, then merge the new layer back: the project is the one that was split.
    var grouped = try ringProject(5,layers:2)
    grouped["lamp1"] = 0.6
    try grouped.renameLayer(0,to:"Front")
    let saved = grouped, bytes = try grouped.encoded()
    let created = try grouped.splitLayer(1,moving:[3],name:"Back lamp")
    #expect(try grouped.mergeLayer(created,into:1) == 1)
    #expect(grouped == saved)
    #expect(try grouped.encoded() == bytes)

    // Equal gains: lights keep their colours. Later layers move down with their gains and names.
    var five = try ringProject(5)
    five["lamp1"] = 0.8
    five["lamp3"] = 0.8
    five["lamp4"] = 1.7
    try five.renameLayer(2,to:"Mid")
    try five.renameLayer(4,to:"Last")
    let before = five, beforeMix = try mix(five), old = Engine.gains(five)
    #expect(try five.mergeLayer(1,into:3,name:"Pair") == 2)
    #expect(Int(five["layers"]) == 4 && five.lights?.map(\.layer) == [0,2,1,2,3])
    #expect(five.lights?.map(\.color) == before.lights?.map(\.color))
    // Lamp 3 had a default gain that depends on its position, so it is stored when it moves.
    #expect(Engine.gains(five) == [old[0],old[2],0.8,1.7] && five.values["lamp0"] == nil && five.values["lamp1"] == Double(old[2]))
    #expect(five.layerNames == ["lamp1":"Mid","lamp2":"Pair","lamp3":"Last"] && five.values["lamp4"] == nil)
    #expect(try Project.read(five.encoded()) == five)
    #expect(worst(beforeMix,try mix(five)) < 0.00001)
    let separate = try CPUReference.sample(BakeScene(before),queries,rays:16,layers:5)
    let joined = try CPUReference.sample(BakeScene(five),queries,rays:16,layers:4)
    for row in queries.indices {
        let parts = CPUReference.layer(separate,row:row,count:5,light:1)+CPUReference.layer(separate,row:row,count:5,light:3)
        #expect(simd_distance(parts,CPUReference.layer(joined,row:row,count:4,light:2)) < 0.00001)
        #expect(CPUReference.layer(separate,row:row,count:5,light:2) == CPUReference.layer(joined,row:row,count:4,light:1))
    }

    // Different gains: the merged layer takes the larger gain and the lights
    // from the quieter layer are dimmed by smaller ÷ larger. Every kind of light scales alike.
    var mixed = Project()
    try mixed.setLights(mixedRig(room),layers:2)
    mixed["lamp0"] = 1.5
    mixed["lamp1"] = 0.5
    let rig = try #require(mixed.lights), loudMix = try mix(mixed)
    var forward = mixed, backward = mixed
    #expect(try forward.mergeLayer(0,into:1) == 0 && backward.mergeLayer(1,into:0) == 0)
    #expect(forward == backward && Int(forward["layers"]) == 1 && Engine.gains(forward) == [1.5])
    #expect(forward.lights?.map(\.layer) == [0,0,0,0] && forward.version == 5)
    #expect(forward.lights?.prefix(2).map(\.color) == rig.prefix(2).map(\.color))
    #expect(forward.lights?[2].color == rig[2].color*Float(0.5/1.5) && forward.lights?[3].color == rig[3].color*Float(0.5/1.5))
    #expect(forward.lights?[3].direction == rig[3].direction && forward.lights?[1].outerConeAngle == rig[1].outerConeAngle)
    #expect(worst(loudMix,try mix(forward)) < 0.00001 && loudMix.contains { simd_reduce_max($0) > 0.01 })
    #expect(try Project.read(forward.encoded()) == forward)

    // A muted layer cannot join a louder one. Two muted layers have equal gains.
    var muted = mixed
    muted["lamp1"] = 0
    let untouched = muted
    #expect(throws: StudioError.self) { try muted.mergeLayer(1,into:0) }
    #expect(throws: StudioError.self) { try muted.mergeLayer(0,into:1) }
    #expect(muted == untouched)
    muted["lamp0"] = 0
    try muted.mergeLayer(1,into:0)
    #expect(Engine.gains(muted) == [0] && muted.lights?.map(\.color) == rig.map(\.color))

    var rejected = before
    #expect(throws: StudioError.self) { try rejected.mergeLayer(2,into:2) }
    #expect(throws: StudioError.self) { try rejected.mergeLayer(5,into:0) }
    #expect(throws: StudioError.self) { try rejected.mergeLayer(0,into:-1) }
    #expect(throws: StudioError.self) { try rejected.mergeLayer(0,into:1,name:"Last") }
    #expect(throws: StudioError.self) { try rejected.mergeLayer(0,into:1,name:"Ring 4") }
    #expect(rejected == before)
    var builtIn = Project()
    #expect(throws: StudioError.self) { try builtIn.mergeLayer(0,into:1) }
    #expect(builtIn == Project())
}

@Test func layerMergeCommandRecordsHistoryAndCanBeUndone() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
    defer { try? FileManager.default.removeItem(at:dir) }
    func file(_ name: String) -> String { dir.appendingPathComponent(name).path }
    func current(_ name: String) throws -> HistoryTimeline {
        try HistoryTimeline(data:Data(contentsOf:URL(fileURLWithPath:file(name))),tool:Studio.cli)
    }
    var history = try HistoryTimeline(data:Project().encoded(),tool:Studio.cli)
    history.enable()
    try history.encoded().write(to:URL(fileURLWithPath:file("Start.nlightproject")))
    try Data(punctual.utf8).write(to:URL(fileURLWithPath:file("Rig.gltf")))
    _ = try Engine.run(["lights",file("Start.nlightproject"),"--from",file("Rig.gltf"),"--out",file("Rig.nlightproject"),"--layers","3"])
    _ = try Engine.run(["layer-split",file("Rig.nlightproject"),"lamp0","--lights","1","--out",file("Split.nlightproject")])
    let merge = ["layer-merge",file("Split.nlightproject"),"lamp0","--from","lamp3","--out",file("Merged.nlightproject")]
    #expect(try Engine.run(merge).contains("\"id\" : \"lamp2\""))
    #expect(throws: (any Error).self) { try Engine.run(merge) }

    // Merging the split layer back gives the project that was split.
    var after = try current("Merged.nlightproject")
    #expect(after.projectId == history.projectId && after.cursor == 3)
    #expect(try after.current == current("Rig.nlightproject").current)
    try after.undo()
    #expect(try after.current == current("Split.nlightproject").current)
    try after.redo()
    #expect(try Project.read(after.current).lights?.map(\.layer) == [0,0,1,1,2])

    // A project without history is edited the same way and stays a plain project.
    try Project.read(after.current).encoded().write(to:URL(fileURLWithPath:file("Plain.nlightproject")))
    let listing = try Engine.run(["layer-merge",file("Plain.nlightproject"),"lamp2","--from","lamp0",
                                  "--out",file("Named.nlightproject"),"--name","Everything else"])
    #expect(listing.contains("Everything else"))
    let named = try Project.read(Data(contentsOf:URL(fileURLWithPath:file("Named.nlightproject"))))
    #expect(named.lights?.map(\.layer) == [1,1,0,0,1] && named.layerNames == ["lamp1":"Everything else"])
    #expect(Engine.help.contains("layer-merge"))

    for bad in [["layer-merge",file("Rig.nlightproject"),"lamp0","--from","lamp0","--out",file("A.nlightproject")],
                ["layer-merge",file("Rig.nlightproject"),"lamp0","--from","lamp3","--out",file("B.nlightproject")],
                ["layer-merge",file("Rig.nlightproject"),"lamp0","--from","1","--out",file("C.nlightproject")],
                ["layer-merge",file("Start.nlightproject"),"lamp0","--from","lamp1","--out",file("D.nlightproject")],
                ["layer-merge",file("Rig.nlightproject"),"lamp0","--from","lamp1","--out",file("E.json")],
                ["layer-merge",file("Rig.nlightproject"),"lamp0","--from","lamp1","--out",file("F.nlightproject"),"--title","X"]] {
        #expect(throws: (any Error).self) { try Engine.run(bad) }
        #expect(!FileManager.default.fileExists(atPath:bad[6]))
    }
}

/// Every 23rd patch of the sample room, so receivers face each wall, the floor and both blocks.
private func spreadQueries(_ scene: BakeScene) throws -> [Triangle] {
    let patches = try scene.patches()
    return stride(from:0,to:patches.count,by:23).map { patches[$0] }
}

private func sum(_ rows: [Float], _ queries: Int, layers: Int, layer: Int) -> Float {
    (0..<queries).reduce(Float(0)) { $0+simd_reduce_add(CPUReference.layer(rows,row:$1,count:layers,light:layer)) }
}

/// Point, spot and directional lights in the sample room, in bake-cube units.
private func mixedRig(_ scene: BakeScene) -> [SceneLight] {
    func metres(_ p: V3) -> V3 { scene.origin+p*scene.extent }
    return [SceneLight(name:"Bulb",positionMeters:metres([0.3,0.8,0.6]),color:[1,0.8,0.6]),
            .spot(name:"Stage",positionMeters:metres([0.6,0.9,0.4]),direction:simd_normalize([0.2,-1,0.3]),
                  innerConeAngle:0.35,outerConeAngle:0.9,color:[0.6,0.8,1]),
            .directional(name:"Sun",direction:simd_normalize([0.4,-1,-0.3]),color:[0.5,0.45,0.4]),
            .spot(name:"Wash",positionMeters:metres([0.5,0.5,0.5]),direction:[1,0,0],color:[0.3,1,0.3])]
}

@Test func spotConesFollowThePunctualFalloff() throws {
    // scale = 1 / max(0.001, cos(inner) − cos(outer)), offset = −cos(outer) · scale.
    let light = SceneLight.spot(name:"S",positionMeters:.zero,direction:[0,-1,0],innerConeAngle:0.3,outerConeAngle:0.7)
    #expect(abs(light.cone.x-1/(cos(0.3 as Float)-cos(0.7 as Float))) < 1e-5)
    #expect(abs(light.cone.y+cos(0.7 as Float)*light.cone.x) < 1e-5)
    #expect(abs(cos(0.3 as Float)*light.cone.x+light.cone.y-1) < 1e-5 && abs(cos(0.7 as Float)*light.cone.x+light.cone.y) < 1e-5)
    #expect(SceneLight.spot(name:"T",positionMeters:.zero,direction:[0,-1,0],innerConeAngle:0.5,outerConeAngle:0.5001).cone.x == 1/Float(0.001))
    #expect(SceneLight(name:"P",positionMeters:.zero).cone == .zero)

    let room = try BakeScene(Project())
    let queries = try spreadQueries(room)
    let centre = room.origin+V3(0.45,0.6,0.55)*room.extent
    var point = Project()
    try point.setLights([SceneLight(name:"Point",positionMeters:centre,color:[1,0.7,0.4])])
    let reference = try CPUReference.sample(BakeScene(point),queries,rays:16,layers:1)
    #expect(reference.contains { $0 > 0.001 })

    // Six cones of half-angle π/2 along ±X, ±Y and ±Z from one position. With
    // inner 0 the squared falloff of each is the squared direction cosine, and
    // those add up to one in every direction, so the six equal the point light.
    let axes: [V3] = [[1,0,0],[-1,0,0],[0,1,0],[0,-1,0],[0,0,1],[0,0,-1]]
    var six = Project()
    try six.setLights(axes.enumerated().map { i,axis in
        .spot(name:"Cone \(i)",positionMeters:centre,direction:axis,innerConeAngle:0,outerConeAngle:.pi/2,color:[1,0.7,0.4])
    },layers:1)
    #expect(six.version == 5)
    let cones = try CPUReference.sample(BakeScene(six),queries,rays:16,layers:1)
    #expect(peak(reference,cones) < 0.00002)

    // One layer per cone: each stays below the point light and lights only its own side.
    try six.setLights(try #require(six.lights))
    let separate = try CPUReference.sample(BakeScene(six),queries,rays:16,layers:6)
    for row in queries.indices {
        let full = CPUReference.layer(reference,row:row,count:1,light:0)
        for k in 0..<6 { #expect(simd_reduce_max(CPUReference.layer(separate,row:row,count:6,light:k)-full) < 0.00001) }
    }
    #expect((0..<6).allSatisfy { sum(separate,queries.count,layers:6,layer:$0) > 0.01 })

    // The cone opens along the stored direction. Just below the ceiling a
    // narrow cone aimed down lights the room and one aimed up lights almost nothing.
    let high = room.origin+V3(0.5,0.97,0.5)*room.extent
    var aimed = Project()
    try aimed.setLights([.spot(name:"Down",positionMeters:high,direction:[0,-1,0],innerConeAngle:0.25,outerConeAngle:0.5),
                         .spot(name:"Up",positionMeters:high,direction:[0,1,0],innerConeAngle:0.25,outerConeAngle:0.5)])
    let rows = try CPUReference.sample(BakeScene(aimed),queries,rays:16,layers:2)
    let down = sum(rows,queries.count,layers:2,layer:0), up = sum(rows,queries.count,layers:2,layer:1)
    #expect(down > 1 && up < 0.2*down)
}

@Test func directionalLightsHaveNoDistanceFalloff() throws {
    var p = Project()
    let axis = simd_normalize(V3(0.4,-1,-0.3))
    try p.setLights([.directional(name:"Sun",direction:axis,color:[0.5,0.45,0.4])])
    #expect(p.version == 5)
    var scene = try BakeScene(p)
    #expect(scene.lights == [RigLight(position:.zero,color:[0.5,0.45,0.4],layer:0,kind:2,direction:axis)])
    let queries = try spreadQueries(scene)
    let sun = try CPUReference.sample(scene,queries,rays:16,layers:1)
    #expect(sun.contains { $0 > 0.001 })

    // A point light 2,000 cube units away along the same direction, with its
    // colour scaled by the point falloff, is the same light to within 1/1,000.
    let far: Float = 2000
    scene.lights = [RigLight(position:V3(repeating:0.5)-axis*far,color:V3(0.5,0.45,0.4)*(0.08+far*far),layer:0)]
    let distant = try CPUReference.sample(scene,queries,rays:16,layers:1)
    var difference: Float = 0, total: Float = 0
    for i in sun.indices where i % 9 >= 6 {
        difference += abs(sun[i]-distant[i])
        total += sun[i]
    }
    #expect(total > 1 && difference < 0.01*total)

    // Where the light comes from does not matter: only its direction is stored.
    var moved = p
    moved.lights?[0].positionMeters = [900,-900,900]
    #expect(try CPUReference.sample(BakeScene(moved),queries,rays:16,layers:1) == sun)
    var opposite = p
    opposite.lights?[0].direction = -axis
    let reversed = try CPUReference.sample(BakeScene(opposite),queries,rays:16,layers:1)
    #expect(peak(reversed,sun) > 0.01)
}

@Test func mixedLightKindsSumPerLayerAndKeepPointProjectsUnchanged() throws {
    let room = try BakeScene(Project())
    let queries = try spreadQueries(room)
    var single = Project(), grouped = Project()
    try single.setLights(mixedRig(room))
    try grouped.setLights(mixedRig(room),layers:2)
    #expect(single.version == 5 && grouped.lights?.map(\.layer) == [0,0,1,1])
    #expect(try Project.read(grouped.encoded()) == grouped)
    let each = try CPUReference.sample(BakeScene(single),queries,rays:16,layers:4)
    let pairs = try CPUReference.sample(BakeScene(grouped),queries,rays:16,layers:2)
    #expect((0..<4).allSatisfy { sum(each,queries.count,layers:4,layer:$0) > 0.01 })
    for row in queries.indices {
        for k in 0..<2 {
            let parts = CPUReference.layer(each,row:row,count:4,light:2*k)+CPUReference.layer(each,row:row,count:4,light:2*k+1)
            #expect(simd_distance(parts,CPUReference.layer(pairs,row:row,count:2,light:k)) < 0.00001)
        }
    }

    // An editor that only knows point lights must not open the file.
    let text = String(decoding:try single.encoded(),as:UTF8.self)
    #expect(text.contains("\"kind\" : \"spot\"") && text.contains("\"kind\" : \"directional\""))
    #expect(throws: StudioError.self) {
        try Project.read(Data(text.replacingOccurrences(of:"\"version\" : 5",with:"\"version\" : 4").utf8))
    }
    // Point lights keep version 4 and gain no new keys.
    var points = Project()
    try points.setLights(mixedRig(room).filter { $0.kind == nil })
    let plain = String(decoding:try points.encoded(),as:UTF8.self)
    #expect(points.version == 4 && !plain.contains("kind") && !plain.contains("direction") && !plain.contains("Cone"))
    #expect(throws: StudioError.self) {
        try Project.read(Data(plain.replacingOccurrences(of:"\"version\" : 4",with:"\"version\" : 5").utf8))
    }

    let rig = try #require(single.lights)
    func rejects(_ change: (inout [SceneLight]) -> Void) {
        var copy = single, lights = rig
        change(&lights)
        copy.lights = lights
        #expect(throws: StudioError.self) { try copy.encoded() }
    }
    rejects { $0[0].direction = [0,-1,0] }
    rejects { $0[0].outerConeAngle = 0.5 }
    rejects { $0[1].direction = nil }
    rejects { $0[1].direction = [0,-2,0] }
    rejects { $0[1].direction = [0,.nan,0] }
    rejects { $0[1].innerConeAngle = 0.9 }
    rejects { $0[1].innerConeAngle = -0.1 }
    rejects { $0[1].outerConeAngle = 1.6 }
    rejects { $0[1].outerConeAngle = nil }
    rejects { $0[2].direction = .zero }
    rejects { $0[2].innerConeAngle = 0.1 }
    // A directional light may sit anywhere. A spot light must stay near the geometry.
    var copy = single
    copy.lights?[2].positionMeters = [500,0,0]
    _ = try BakeScene(copy)
    copy.lights?[1].positionMeters = [500,0,0]
    #expect(throws: StudioError.self) { try BakeScene(copy) }
    #expect(throws: StudioError.self) { try LayerStudy.run(single) }
}

@Test func spotAndDirectionalLightsMatchOnCPUAndMetal() throws {
    let room = try BakeScene(Project())
    var p = Project()
    try p.setLights(mixedRig(room),layers:3)
    let scene = try BakeScene(p)
    let queries = try spreadQueries(scene)
    let cpu = try CPUReference.sample(scene,queries,rays:16,layers:3)
    let gpu = try Sampler.run(scene,queries,rays:16,layers:3,batchLimit:23)
    #expect(cpu.count == gpu.count && cpu.contains { $0 > 0.001 })
    #expect(peak(cpu,gpu) < 0.0001)
    // One layer per light, so a kind that disagrees cannot hide in a sum.
    try p.setLights(mixedRig(room))
    let each = try BakeScene(p)
    let cpuEach = try CPUReference.sample(each,queries,rays:16,layers:4)
    let gpuEach = try Sampler.run(each,queries,rays:16,layers:4)
    for k in 0..<4 {
        #expect(sum(gpuEach,queries.count,layers:4,layer:k) > 0.01)
        let worst = queries.indices.map {
            simd_reduce_max(abs(CPUReference.layer(cpuEach,row:$0,count:4,light:k)-CPUReference.layer(gpuEach,row:$0,count:4,light:k)))
        }.max() ?? 1
        #expect(worst < 0.0001)
    }
    print("Spot and directional lights CPU / Metal · peak \(peak(cpu,gpu)) · per light \(peak(cpuEach,gpuEach))")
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
