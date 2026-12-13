import Foundation
import CryptoKit
import Darwin
import Testing
#if STUDIO_SUITE
@testable import StudioHistory
#else
@testable import StudioKit
#endif

private let abcSHA256 = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"

private func referenceFixture() throws -> (URL,URL,URL) {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("reference-"+UUID().uuidString,isDirectory:true)
    let project = root.appendingPathComponent("Art/Hero.terrainproject",isDirectory:false)
    let file = root.appendingPathComponent("Art/Clips/歩く 01.nmotion",isDirectory:false)
    try fm.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
    try Data("{}".utf8).write(to:project)
    try Data("abc".utf8).write(to:file)
    return (root,project,file)
}

@Test func referenceIsPortableAndRefreshIsExplicit() throws {
    let (root,project,file) = try referenceFixture()
    let fm = FileManager.default
    defer { try? fm.removeItem(at:root) }
    let ref = try HistoryReference.make(file:file,relativeTo:project,kind:"motion.clip",role:"walk_01")
    #expect(ref.path == "Clips/歩く 01.nmotion")
    #expect(ref.sha256 == abcSHA256)
    #expect(ref.status(relativeTo:project) == "current")
    let data = try JSONEncoder().encode(ref)
    let fields = try JSONDecoder().decode([String:String].self,from:data)
    #expect(fields == ["kind":"motion.clip","role":"walk_01","path":ref.path,"sha256":abcSHA256])
    #expect(!String(decoding:data,as:UTF8.self).contains(root.lastPathComponent))
    let restored = try JSONDecoder().decode(HistoryReference.self,from:data)
    #expect(restored == ref)
    // Move the whole project then change a single byte without changing size.
    let moved = root.appendingPathComponent("Renamed",isDirectory:true)
    try fm.moveItem(at:project.deletingLastPathComponent(),to:moved)
    let current = moved.appendingPathComponent(project.lastPathComponent)
    let clip = moved.appendingPathComponent(ref.path)
    #expect(restored.status(relativeTo:current) == "current")
    try Data("abd".utf8).write(to:clip,options:.atomic)
    #expect(restored.status(relativeTo:current) == "changed")
    #expect(restored.sha256 == abcSHA256)
    let refreshed = try restored.relink(file:clip,relativeTo:current)
    #expect(refreshed.sha256 != restored.sha256)
    #expect(refreshed.status(relativeTo:current) == "current")
    let renamed = moved.appendingPathComponent("Run.nmotion")
    try fm.moveItem(at:clip,to:renamed)
    #expect(restored.status(relativeTo:current) == "missing")
    let replacement = try restored.relink(file:renamed,relativeTo:current)
    #expect(replacement.kind == ref.kind && replacement.role == ref.role)
    #expect(replacement.path == "Run.nmotion" && replacement.sha256 == refreshed.sha256)
    #expect(replacement.status(relativeTo:current) == "current")
}

@Test func referenceFolderHashesExactlyOneManifest() throws {
    let (root,project,file) = try referenceFixture()
    let fm = FileManager.default
    defer { try? fm.removeItem(at:root) }
    let folder = project.deletingLastPathComponent().appendingPathComponent("Island.terrain",isDirectory:true)
    let manifest = folder.appendingPathComponent("manifest.json")
    try fm.createDirectory(at:folder,withIntermediateDirectories:false)
    #expect(throws:HistoryError.self) { try HistoryReference.make(file:folder,relativeTo:project,kind:"terrain",role:"ground") }
    let bytes = Data(#"{"version":1}"#.utf8)
    try bytes.write(to:manifest)
    let ref = try HistoryReference.make(file:folder,relativeTo:project,kind:"terrain",role:"ground")
    #expect(ref.path == "Island.terrain")
    #expect(ref.sha256 == SHA256.hash(data:bytes).map { String(format:"%02x",$0) }.joined())
    try Data([1,2,3]).write(to:folder.appendingPathComponent("height.u16"))
    #expect(ref.status(relativeTo:project) == "current")
    try Data(#"{"version":2}"#.utf8).write(to:manifest)
    #expect(ref.status(relativeTo:project) == "changed")
    try fm.removeItem(at:manifest)
    #expect(ref.status(relativeTo:project) == "missing")
    try fm.createSymbolicLink(at:manifest,withDestinationURL:file)
    #expect(ref.status(relativeTo:project) == "unsafe")
    #expect(throws:HistoryError.self) { try ref.relink(file:folder,relativeTo:project) }
}

@Test func referenceChecksEveryPathComponentAndFileType() throws {
    let (root,project,file) = try referenceFixture()
    let fm = FileManager.default
    defer { try? fm.removeItem(at:root) }
    let ref = try HistoryReference.make(file:file,relativeTo:project,kind:"nmotion",role:"hero")
    let outside = root.appendingPathComponent("Art-Elsewhere",isDirectory:true)
    try fm.createDirectory(at:outside,withIntermediateDirectories:false)
    let target = outside.appendingPathComponent(file.lastPathComponent)
    try Data("abc".utf8).write(to:target)
    for path in [target,project,project.deletingLastPathComponent(),
                 project.deletingLastPathComponent().appendingPathComponent("../Art-Elsewhere/clip.nmotion"),
                 URL(string:"https://example.invalid/clip.nmotion")!,
                 URL(string:"file://remote.invalid/Share/clip.nmotion")!] {
        #expect(throws:HistoryError.self) { try ref.relink(file:path,relativeTo:project) }
    }
    try fm.removeItem(at:file)
    try fm.createSymbolicLink(at:file,withDestinationURL:target)
    #expect(ref.status(relativeTo:project) == "unsafe")
    #expect(throws:HistoryError.self) { try ref.relink(file:file,relativeTo:project) }
    try fm.removeItem(at:file)
    try fm.linkItem(at:target,to:file)
    #expect(ref.status(relativeTo:project) == "unsafe")
    try fm.removeItem(at:file)
    try #require(mkfifo(file.path,0o600) == 0)
    #expect(ref.status(relativeTo:project) == "unsafe")
    try fm.removeItem(at:file.deletingLastPathComponent())
    try fm.createSymbolicLink(at:file.deletingLastPathComponent(),withDestinationURL:outside)
    #expect(ref.status(relativeTo:project) == "unsafe")
    #expect(throws:HistoryError.self) { try ref.relink(file:file,relativeTo:project) }
    let alias = root.appendingPathComponent("alias")
    try fm.createSymbolicLink(at:alias,withDestinationURL:project.deletingLastPathComponent())
    #expect(ref.status(relativeTo:alias.appendingPathComponent(project.lastPathComponent)) == "unsafe")
    try fm.removeItem(at:project)
    try fm.createSymbolicLink(at:project,withDestinationURL:target)
    #expect(ref.status(relativeTo:project) == "unsafe")
}

@Test func referenceRejectsCredentialPathsAndMalformedMetadata() throws {
    let (root,project,file) = try referenceFixture()
    defer { try? FileManager.default.removeItem(at:root) }
    for path in ["","../asset","a/../clip","a/./clip","a//clip","/absolute/path/key","clip/",
                 "folder\\file","~/.env","file:local","%2e%2e/clip","a\u{0}b","a\nb",".hidden/file",
                 ".ssh/id_rsa","token.json","Assets/.env","Keys/PRIVATE.PEM","vault.keychain-db",
                 "credentials.json","private.p12","a/"+String(repeating:"x",count:256)] {
        let ref = HistoryReference(kind:"motion",role:"hero",path:path,sha256:abcSHA256)
        #expect(throws:HistoryError.self) { try ref.validate() }
        #expect(ref.status(relativeTo:project) == "unsafe")
        #expect(throws:HistoryError.self) { try JSONEncoder().encode(ref) }
        let data = try JSONEncoder().encode(["kind":"motion","role":"hero","path":path,"sha256":abcSHA256])
        #expect(throws:HistoryError.self) { try JSONDecoder().decode(HistoryReference.self,from:data) }
    }
    for key in ["","two words","../asset","role:other",".lead","trailing.","a..b","key\n",String(repeating:"z",count:65)] {
        #expect(throws:HistoryError.self) { try HistoryReference.make(file:file,relativeTo:project,kind:key,role:"role") }
        #expect(throws:HistoryError.self) { try HistoryReference.make(file:file,relativeTo:project,kind:"kind",role:key) }
    }
    for hash in ["",abcSHA256.uppercased(),abcSHA256+"f",String(repeating:"g",count:64)] {
        let ref = HistoryReference(kind:"file",role:"source",path:"asset",sha256:hash)
        #expect(throws:HistoryError.self) { try ref.validate() }
        #expect(ref.status(relativeTo:project) == "unsafe")
    }
}

@Test func referenceStreamingHashIncludesPartialLastBlockAndEmptyFiles() throws {
    let (root,project,file) = try referenceFixture()
    defer { try? FileManager.default.removeItem(at:root) }
    for count in [0,65_536,131_079] {
        let data = Data((0..<count).map { UInt8(truncatingIfNeeded:$0) })
        try data.write(to:file)
        let ref = try HistoryReference.make(file:file,relativeTo:project,kind:"file",role:"binary")
        #expect(ref.sha256 == SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined())
        #expect(ref.status(relativeTo:project) == "current")
    }
}

@Test func referenceRelinkSurvivesReloadUndoAndRedo() throws {
    let (root,project,file) = try referenceFixture()
    defer { try? FileManager.default.removeItem(at:root) }
    let payload = Data(#"{"format":"sample","version":1,"name":"Hero"}"#.utf8)
    try payload.write(to:project)
    var timeline = try HistoryTimeline(data:payload,tool:"sample")
    timeline.enable()
    let original = try HistoryReference.make(file:file,relativeTo:project,kind:"motion",role:"walk")
    try timeline.link(original)
    try Data("updated".utf8).write(to:file,options:.atomic)
    #expect(timeline.references.first?.status(relativeTo:project) == "changed")
    let refreshed = try original.relink(file:file,relativeTo:project)
    try timeline.link(refreshed)
    let serialized = try timeline.encoded()
    #expect(!String(decoding:serialized,as:UTF8.self).contains(root.lastPathComponent))
    var reopened = try HistoryTimeline(data:serialized,tool:"sample")
    try reopened.verify()
    #expect(reopened.references == [refreshed])
    try reopened.undo()
    #expect(reopened.references == [original])
    #expect(reopened.references.first?.status(relativeTo:project) == "changed")
    try reopened.redo()
    #expect(reopened.references.first?.status(relativeTo:project) == "current")
    try reopened.unlink(role:"walk")
    #expect(reopened.references.isEmpty)
    try reopened.undo()
    #expect(reopened.references == [refreshed])
    #expect(reopened.current == payload)
    try reopened.verify()
}
