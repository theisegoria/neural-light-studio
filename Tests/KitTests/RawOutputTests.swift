import Foundation
import Testing
@testable import StudioKit

@Test func rawOutputNeverReplacesAFile() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("raw-"+UUID().uuidString,isDirectory:true)
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
    defer { try? FileManager.default.removeItem(at:folder) }
    let source = folder.appendingPathComponent("Room.nlightproject"), gains = folder.appendingPathComponent("Room.nlightcurves")
    var project = Project()
    project["level"] = 2
    project["rays"] = 16
    project["epochs"] = 2
    try project.encoded().write(to:source)
    try Data(#"{"format":"neurallight.curves","schemaVersion":1,"layers":{"lamp0":{"kind":"steady","gain":0.25}}}"#.utf8).write(to:gains)
    let commands = [["sample",source.path,"--cpu","--out"],["sample",source.path,"--out"],["probes",source.path,"--out"],
                    ["curves",source.path,gains.path,"--time","1","--out"]]
    for (i,command) in commands.enumerated() {
        let ending = command[0] == "curves" ? ".nlightproject" : ".f32"
        let taken = folder.appendingPathComponent("taken\(i)"+ending), free = folder.appendingPathComponent("free\(i)"+ending)
        try Data("work".utf8).write(to:taken)
        #expect(throws:(any Error).self) { try Engine.run(command+[taken.path]) }
        #expect(try Data(contentsOf:taken) == Data("work".utf8))
        _ = try Engine.run(command+[free.path])
        #expect(try !Data(contentsOf:free).isEmpty)
    }
}
