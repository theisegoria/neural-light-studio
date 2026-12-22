import Foundation
import Testing
#if STUDIO_SUITE
@testable import StudioLink
#else
@testable import StudioKit
#endif

private func linkSandbox() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("studio-link-test-"+UUID().uuidString)
    try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
    return dir
}

private func linkFixture(_ dir: URL) throws -> URL {
    let file = dir.appendingPathComponent("test.facetrack")
    try Data([70,84,82,75,3,0,61,0,0,1,2,3]).write(to:file)
    return file
}

@Test func linkCanonicalTicketChecksumAndReplies() throws {
    let root = try linkSandbox()
    defer { try? FileManager.default.removeItem(at:root) }
    let f = try linkFixture(root)
    let bytes = try Data(contentsOf:f)
    #expect(StudioLink.checksum(Data("123456789".utf8)) == 0xcbf43926)
    let t = try StudioLink.send(f,channel:"test",id:"slot_1",tool:"face-animation",root:root)
    let folder = root.appendingPathComponent("test")
    let exact = #"{"assetId":"slot_1","assetKind":"facetrack","authority":"presentation","bytes":12,"crc32":\#(t.crc32),"format":"studiolink.ticket","formatVersion":3,"path":"asset-1.facetrack","schemaVersion":1,"seq":1,"tool":"face-animation","toolVersion":"\#(Studio.version)"}"#
    #expect(try Data(contentsOf:folder.appendingPathComponent("ticket-1.json")) == Data(exact.utf8))
    #expect(try Data(contentsOf:folder.appendingPathComponent(t.path)) == bytes)
    #expect(try StudioLink.status(channel:"test",sequence:1,root:root) == nil)
    let ack = folder.appendingPathComponent("ack-1.json")
    try Data(#"{"format":"studiolink.ack","message":"frame 29","schemaVersion":1,"seq":1,"status":"applied"}"#.utf8).write(to:ack)
    #expect(try StudioLink.status(channel:"test",sequence:1,root:root)?.message == "frame 29")
    try Data(#"{"format":"studiolink.ack","message":"stale","schemaVersion":1,"seq":2,"status":"applied"}"#.utf8).write(to:ack)
    #expect(throws:LinkError.self) { try StudioLink.status(channel:"test",sequence:1,root:root) }
}

@Test func linkKeepsAuthoringHistoryPrivate() throws {
    let root = try linkSandbox()
    defer { try? FileManager.default.removeItem(at:root) }
    for (kind,tool) in [("facestyle","face-animation"),("hapticrules","haptic-composer")] {
        let source = root.appendingPathComponent("sample."+kind)
        let content = #"{"format":"io.github.theisegoria.hapticcomposer","version":1,"values":{"value":0.25}}"#
        let enrolled = Data((content.dropLast() + #","suite":{"history":"private","references":["private"]}}"#).utf8)
        try enrolled.write(to:source)
        let ticket = try StudioLink.send(source,channel:"test",id:"demo",tool:tool,root:root)
        let sent = try Data(contentsOf:root.appendingPathComponent("test/"+ticket.path))
        let visible = try JSONSerialization.jsonObject(with:sent) as? NSDictionary
        #expect(visible == (try JSONSerialization.jsonObject(with:Data(content.utf8)) as? NSDictionary))
        #expect(ticket.crc32 == StudioLink.checksum(sent) && ticket.bytes == sent.count)
        #expect(try Data(contentsOf:source) == enrolled)
        try Data(content.utf8).write(to:source)
        let plain = try StudioLink.send(source,channel:"test",id:"demo",tool:tool,root:root)
        #expect(try Data(contentsOf:root.appendingPathComponent("test/"+plain.path)) == Data(content.utf8))
    }
}

@Test func linkPrunesOnlyMatchingSeries() throws {
    let root = try linkSandbox()
    let fm = FileManager.default
    defer { try? fm.removeItem(at:root) }
    let f = try linkFixture(root)
    let folder = try StudioLink.directory("test",root:root)
    let unrelated = folder.appendingPathComponent("notes.txt")
    try Data("keep".utf8).write(to:unrelated)
    for i in 1...35 {
        let t = try StudioLink.send(f,channel:"test",id:i == 2 ? "other" : "test",tool:"face-animation",root:root)
        #expect(t.seq == UInt64(i))
    }
    let kept = try StudioLink.slots(folder)
    #expect(kept.count == 33 && kept[0].seq == 2 && kept[1].seq == 4)
    #expect(try Data(contentsOf:unrelated) == Data("keep".utf8))
    for prefix in ["asset-","ticket-"] {
        let files = try fm.contentsOfDirectory(atPath:folder.path).filter { $0.hasPrefix(prefix) }
        #expect(files.count == 33)
    }
    #expect(throws:LinkError.self) { try StudioLink.status(channel:"test",sequence:1,root:root) }
}

@Test func linkRejectsUnsafeInputsAndMalformedState() throws {
    let root = try linkSandbox()
    let fm = FileManager.default
    defer { try? fm.removeItem(at:root) }
    let f = try linkFixture(root)
    for name in ["", ".", "..", "../test","a/b","a b","hello\n",String(repeating:"x",count:65)] {
        #expect(throws:LinkError.self) { try StudioLink.directory(name,root:root) }
        #expect(throws:LinkError.self) { try StudioLink.send(f,channel:"a",id:name,tool:"face-animation",root:root) }
    }
    let redirected = root.appendingPathComponent("alias")
    try fm.createSymbolicLink(at:redirected,withDestinationURL:root)
    #expect(throws:LinkError.self) { try StudioLink.directory("alias",root:root) }
    let linked = root.appendingPathComponent("alias.facetrack")
    try fm.createSymbolicLink(at:linked,withDestinationURL:f)
    #expect(throws:LinkError.self) { try StudioLink.send(linked,channel:"a",id:"a",tool:"face-animation",root:root) }
    #expect(throws:LinkError.self) { try StudioLink.send(f,channel:"a",id:"a",tool:"neural-motion",root:root) }
    let a = try StudioLink.directory("a",root:root)
    try Data("1 facetrack broken".utf8).write(to:a.appendingPathComponent("head"))
    #expect(throws:LinkError.self) { try StudioLink.send(f,channel:"a",id:"a",tool:"face-animation",root:root) }
    try Data([70,84,82,75,4,0,61,0]).write(to:f)
    #expect(throws:LinkError.self) { try StudioLink.send(f,channel:"b",id:"a",tool:"face-animation",root:root) }
}

@Test func linkTerrainIsAtomicAndSeparatesSimulationFromScatter() throws {
    let root = try linkSandbox()
    let fm = FileManager.default
    defer { try? fm.removeItem(at:root) }
    let terrain = root.appendingPathComponent("Test.terrain")
    let layers = terrain.appendingPathComponent("scatter")
    try fm.createDirectory(at:layers,withIntermediateDirectories:true)
    for file in ["rivers.json","lakes.json","scene.gltf","height.u16","soil.u16","sediment.u16","bedrock.u16",
                 "wetness.u8","protected.u8","filled.u16","flow_direction.u8","flow_accumulation.u32","private.txt"] {
        try Data([1,2,3]).write(to:terrain.appendingPathComponent(file))
    }
    try Data(#"{"format":"terrain","version":1,"versionMinor":2,"scatter":[{"id":"pine"}]}"#.utf8)
        .write(to:terrain.appendingPathComponent("manifest.json"))
    for file in ["pine.json","pine.instances.f32","pine.class.u16","pine.cell.u32"] {
        try Data().write(to:layers.appendingPathComponent(file))
    }
    for scatter in [false,true] {
        let ticket = try StudioLink.send(terrain,channel:"host",id:"world",tool:"terrain-studio",scatter:scatter,root:root)
        #expect(ticket.authority == (scatter ? "presentation" : "simulation"))
        let data = try Data(contentsOf:root.appendingPathComponent("host/"+ticket.path))
        #expect(data.starts(with:"SLB1".utf8))
        #expect(data.range(of:Data("private.txt".utf8)) == nil)
        #expect((data.range(of:Data("height.u16".utf8)) == nil) == scatter)
        #expect(data.range(of:Data("scatter/pine.json".utf8)) != nil)
        #expect(StudioLink.checksum(data) == ticket.crc32)
    }
}

/// Structural transport fixture. Terrain Studio separately checks physical
/// consistency by regenerating the mesh from the ground and authored layers.
func linkVolumeFixture(_ root: URL) throws -> URL {
    let folder = root.appendingPathComponent("Sample.terrain")
    let fm = FileManager.default
    try fm.createDirectory(at:folder.appendingPathComponent("volume"),withIntermediateDirectories:true)
    for name in ["rivers.json","lakes.json","soil.u16","sediment.u16","bedrock.u16","wetness.u8",
                 "protected.u8","filled.u16","flow_direction.u8","flow_accumulation.u32","volume/unused.txt"] {
        try Data([1]).write(to:folder.appendingPathComponent(name))
    }
    var buffer = Data()
    for n:Float in [0,0,0,1,0,0,0,1,0] {
        withUnsafeBytes(of:n.bitPattern.littleEndian) { buffer.append(contentsOf:$0) }
    }
    let gltf: [String:Any] = [
        "asset":["version":"2.0"],"scenes":[["nodes":[0]]],"nodes":[["mesh":0]],
        "buffers":[["byteLength":buffer.count,"uri":"data:application/octet-stream;base64,"+buffer.base64EncodedString()]],
        "bufferViews":[["buffer":0,"byteLength":buffer.count]],
        "accessors":[["bufferView":0,"count":3,"componentType":5126,"type":"VEC3"]],
        "meshes":[["primitives":[["attributes":["POSITION":0]]]]]
    ]
    let mesh = try JSONSerialization.data(withJSONObject:gltf)
    let height = Data(repeating:0,count:65*65*2)
    try mesh.write(to:folder.appendingPathComponent("scene.gltf"))
    try height.write(to:folder.appendingPathComponent("height.u16"))
    let index = #"{"schemaVersion":1,"brickSide":8,"bandCells":3,"unitsPerCell":8192,"cellM":0.5,"bricks":[{"firstSample":0,"index":[0,0,0]}]}"#
    let fields = [Data(index.utf8),Data(repeating:0,count:1024),Data(repeating:1,count:512)]
    var members = [[String:Any]]()
    for (path,data) in zip(StudioLink.VolumeAssets.paths,fields) {
        try data.write(to:folder.appendingPathComponent(path))
        members.append(["path":path,"bytes":data.count,"crc32":StudioLink.checksum(data)])
    }
    let volume:[String:Any] = [
        "schemaVersion":1,"brickSide":8,"cellM":0.5,"brickCount":1,"denseBrickCount":1,
        "vertices":3,"triangles":1,"heightCRC32":StudioLink.checksum(height),"meshBytes":mesh.count,
        "meshCRC32":StudioLink.checksum(mesh),"members":members
    ]
    let header:[String:Any] = [
        "format":"terrain","version":1,"versionMinor":3,"width":65,"height":65,"byteOrder":"little",
        "spacingMeters":1,"verticalMetersPerUnit":0.01,"mesh":"scene.gltf","meshStep":0.5,
        "layout":"row-major-zx","volume":volume
    ]
    try JSONSerialization.data(withJSONObject:header).write(to:folder.appendingPathComponent("manifest.json"))
    return folder
}

@Test func linkVolumeTransferPinsGroundAndCaveFiles() throws {
    let root = try linkSandbox()
    defer { try? FileManager.default.removeItem(at:root) }
    let folder = try linkVolumeFixture(root)
    let id = try StudioLink.send(folder,channel:"test",id:"caves",tool:"terrain-studio",root:root)
    #expect(id.authority == "simulation")
    let bytes = try Data(contentsOf:root.appendingPathComponent("test/"+id.path))
    #expect(StudioLink.checksum(bytes) == id.crc32)
    #expect(bytes.range(of:Data("volume/unused.txt".utf8)) == nil)
    for name in StudioLink.VolumeAssets.paths + ["scene.gltf","height.u16"] {
        #expect(bytes.range(of:Data(name.utf8)) != nil)
        let file = folder.appendingPathComponent(name)
        let original = try Data(contentsOf:file)
        var edited = original
        edited[0] ^= 1
        try edited.write(to:file)
        #expect(throws:LinkError.self) { try StudioLink.bundle(folder,scatter:false) }
        try original.write(to:file)
    }
    let manifest = folder.appendingPathComponent("manifest.json")
    var object = try #require(try JSONSerialization.jsonObject(with:Data(contentsOf:manifest)) as? [String:Any])
    object["versionMinor"] = 2
    try JSONSerialization.data(withJSONObject:object).write(to:manifest)
    #expect(throws:LinkError.self) { try StudioLink.bundle(folder,scatter:false) }
    object["versionMinor"] = 3
    try JSONSerialization.data(withJSONObject:object).write(to:manifest)
    let dir = folder.appendingPathComponent("volume")
    let original = root.appendingPathComponent("real")
    try FileManager.default.moveItem(at:dir,to:original)
    try FileManager.default.createSymbolicLink(at:dir,withDestinationURL:original)
    #expect(throws:LinkError.self) { try StudioLink.bundle(folder,scatter:false) }
}

@Test func linkRecognisesOptionalModelVersionsAndStopsAtKnownLayouts() throws {
    let dir = try linkSandbox()
    defer { try? FileManager.default.removeItem(at:dir) }
    let fixtures: [(String,String,String,UInt8)] = [
        ("neural-motion","nmotion","NMOT",3),
        ("neural-skin","nskinmodel","NSKN",4),
        ("neural-light","nlight","NLGT",3)
    ]
    for (tool,ext,magic,latest) in fixtures {
        let file = dir.appendingPathComponent("header."+ext)
        // Only exercise transport header negotiation. Full model readers test
        // the additional sections independently before a game can accept one.
        for version in 1...latest {
            let header = Data(magic.utf8) + Data([version,0,0,0])
            try header.write(to:file)
            let t = try StudioLink.send(file,channel:"versions",id:ext,tool:tool,root:dir)
            #expect(t.formatVersion == Int(version))
            #expect(try Data(contentsOf:dir.appendingPathComponent("versions/"+t.path)) == header)
        }
        try (Data(magic.utf8) + Data([latest+1,0,0,0])).write(to:file)
        #expect(throws:LinkError.self) { try StudioLink.send(file,channel:"versions",id:ext,tool:tool,root:dir) }
    }
}

@Test func linkVoxelVersionsPreserveCanonicalTicketsAndPayloads() throws {
    let root = try linkSandbox()
    defer { try? FileManager.default.removeItem(at:root) }
    var seq: UInt64 = 0
    for major: UInt8 in [1,2,0,3] {
        for (kind,magic) in [("svo","SVOB"),("svoedits","SVOE")] {
            let path = root.appendingPathComponent("fixture."+kind)
            let bytes = Data(magic.utf8)+Data([major,0,0,0,0xff,1,2,3])
            try bytes.write(to:path)
            if major == 0 || major == 3 {
                #expect(throws:LinkError.self) { try StudioLink.send(path,channel:"world",id:"wall",tool:"svo-bake",root:root) }
                continue
            }
            seq += 1
            let ticket = try StudioLink.send(path,channel:"world",id:"wall",tool:"svo-bake",root:root)
            #expect(ticket.seq == seq && ticket.assetKind == kind && ticket.formatVersion == Int(major))
            #expect(ticket.bytes == bytes.count && ticket.crc32 == StudioLink.checksum(bytes))
            let folder = root.appendingPathComponent("world")
            let expected = #"{"assetId":"wall","assetKind":"\#(kind)","authority":"presentation","bytes":12,"crc32":\#(ticket.crc32),"format":"studiolink.ticket","formatVersion":\#(major),"path":"asset-\#(seq).\#(kind)","schemaVersion":1,"seq":\#(seq),"tool":"svo-bake","toolVersion":"\#(Studio.version)"}"#
            #expect(try Data(contentsOf:folder.appendingPathComponent("ticket-\(seq).json")) == Data(expected.utf8))
            #expect(try Data(contentsOf:folder.appendingPathComponent(ticket.path)) == bytes)
        }
    }
    let slots = try StudioLink.slots(root.appendingPathComponent("world"))
    #expect(slots.count == 4)
}

@Test func linkErrorsKeepNumbersPlain() {
    #expect(LinkError("Frame \(12345) of \(UInt64(9876543)).").errorDescription == "Frame 12345 of 9876543.")
}
