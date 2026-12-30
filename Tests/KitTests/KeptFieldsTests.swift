import Foundation
import Testing
@testable import StudioKit

/// Serialized, because some of these set the app's one switch.
@Suite(.serialized) struct KeptFieldsTests {
    private final class Count { var trainings = 0 }

    private func small(_ rays: Double = 4) -> Project {
        var project = Project()
        project["level"] = 2
        project["rays"] = rays
        project["epochs"] = 1
        return project
    }

    private func inFolder(_ body: (URL, TrainedResults) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kept-"+UUID().uuidString,isDirectory:true)
        defer { try? FileManager.default.removeItem(at:folder) }
        try body(folder,TrainedResults(directory:folder,discard:{ try FileManager.default.removeItem(at:$0) }))
    }

    /// A cache of its own is what the app has after a new start.
    private func get(_ project: Project, _ results: TrainedResults?, retrain: Bool = false, keepsAfter: Duration = keptAfter,
                     _ count: Count) throws -> Bake {
        try FieldCache(results:{ results },keepsAfter:keepsAfter).get(project,retrain:retrain,began:{ count.trainings += 1 })
    }

    @Test func aTrainedFieldComesBackAfterANewStart() throws {
        try inFolder { _,results in
            let count = Count(), project = small()
            let trained = try get(project,results,retrain:true,count)
            #expect(count.trainings == 1 && results.entries.count == 1)
            let back = try get(project,results,count)
            #expect(count.trainings == 1)
            #expect(back.field.bytes == trained.field.bytes && back.rows == trained.rows)
            #expect(back.probes.table == trained.probes.table)

            // What never reaches the trainer finds the same result, everything else doesn't.
            var remixed = project
            remixed.name = "Other name"
            remixed["exposure"] = 1
            remixed["lamp0"] = 0.25
            #expect(try remixed.trainingKey() == project.trainingKey())
            for (name,value) in [("rays",5.0),("level",3),("epochs",2)] {
                var other = project
                other[name] = value
                #expect(try other.trainingKey() != project.trainingKey())
            }
            // Start Run trains again even so.
            _ = try get(project,results,retrain:true,count)
            #expect(count.trainings == 2 && results.entries.count == 1)
        }
    }

    @Test func aShortTrainingOfTheEditorIsNotKept() throws {
        try inFolder { _,results in
            let count = Count()
            _ = try get(small(),results,keepsAfter:.seconds(3600),count)
            #expect(results.entries.isEmpty)
            _ = try get(small(),results,keepsAfter:.zero,count)
            #expect(count.trainings == 2 && results.entries.count == 1)
        }
    }

    @Test func nothingIsKeptWithoutTheSwitch() throws {
        #expect(TrainedResults.current == nil)
        let count = Count()
        _ = try get(small(),nil,retrain:true,count)
        _ = try get(small(),nil,count)
        #expect(count.trainings == 2)
    }

    @Test func twoWindowsKeepTheirOwnFields() throws {
        try inFolder { _,results in
            let count = Count()
            let first = try get(small(4),results,retrain:true,count), second = try get(small(9),results,retrain:true,count)
            #expect(results.entries.count == 2 && first.rows != second.rows)
            #expect(try get(small(4),results,count).field.bytes == first.field.bytes)
            #expect(try get(small(9),results,count).field.bytes == second.field.bytes)
            #expect(count.trainings == 2)
        }
    }

    @Test func aDamagedResultIsSetAsideAndNeverRead() throws {
        try inFolder { folder,results in
            let count = Count(), project = small()
            _ = try get(project,results,retrain:true,count)
            let file = try #require(results.entries.first?.file)
            let whole = try Data(contentsOf:file)
            var broken = whole
            broken[broken.count-1] ^= 1
            // The new training must not be kept, however slow this Mac is: a kept one takes the damaged file's name.
            // One changed byte, then half a file.
            for damaged in [broken,Data(whole.prefix(whole.count/2))] {
                try damaged.write(to:file)
                let before = count.trainings
                _ = try get(project,results,keepsAfter:.seconds(3600),count)
                #expect(count.trainings == before+1)
                #expect(!FileManager.default.fileExists(atPath:file.path))
                let names = try FileManager.default.contentsOfDirectory(atPath:folder.path)
                #expect(try names.contains { try Data(contentsOf:folder.appendingPathComponent($0)) == damaged })
            }
            // Whole for the store, but no field.
            results.store(Data("no field".utf8),key:try project.trainingKey(),name:"",seconds:9)
            let before = count.trainings
            _ = try get(project,results,keepsAfter:.seconds(3600),count)
            #expect(count.trainings == before+1 && results.entries.isEmpty)
        }
    }

    @Test func aResultFromANewerVersionStaysWhereItIs() throws {
        try inFolder { folder,results in
            let count = Count(), project = small()
            _ = try get(project,results,retrain:true,count)
            let file = try #require(results.entries.first?.file)
            var data = try Data(contentsOf:file)
            let version = try #require(data.range(of:Data(#""version":1"#.utf8)))
            data.replaceSubrange(version,with:Data(#""version":2"#.utf8))
            try data.write(to:file)
            _ = try get(project,results,keepsAfter:.seconds(3600),count)   // Not kept, however slow this Mac is.
            #expect(count.trainings == 2)
            #expect(try Data(contentsOf:file) == data)
            #expect(try FileManager.default.contentsOfDirectory(atPath:folder.path) == [file.lastPathComponent])
        }
    }

    @Test func onlyThePersonsOwnExportCountsAsExported() throws {
        try inFolder { folder,results in
            TrainedResults.current = results
            defer { TrainedResults.current = nil }
            let project = small(6)
            _ = try Engine.bake(project,retrain:true,progress:{ _,_ in })
            let key = try project.trainingKey()
            // Send to Game writes a copy in this way.
            let copy = folder.deletingLastPathComponent().appendingPathComponent(UUID().uuidString+".nlight")
            defer { try? FileManager.default.removeItem(at:copy) }
            try Engine.export(project,to:copy)
            #expect(results.entry(for:key)?.exported == false)
            Engine.markExported(project)
            #expect(results.entry(for:key)?.exported == true)
        }
    }

    @Test func aTrainedDoorComesBack() throws {
        try inFolder { _,results in
            TrainedResults.current = results
            defer { TrainedResults.current = nil }
            let project = small(), count = Count()
            let trained = try DoorBake.baked(project,retrain:true) { count.trainings += 1 }
            let back = try DoorBake.baked(project) { count.trainings += 1 }
            #expect(count.trainings == 1)
            #expect(back.patch.bytes == trained.patch.bytes && back.patch.base.bytes == trained.patch.base.bytes)
            #expect(back.exposure == trained.exposure && back.report.gains == trained.report.gains)
            var remixed = project
            remixed["lamp0"] = 0.25
            #expect(try DoorBake.key(remixed) != DoorBake.key(project))
        }
    }
}
