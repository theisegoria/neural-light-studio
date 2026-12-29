import Foundation
import Testing
@testable import StudioKit

@Test func onlyALongUnexportedBakeAsksBeforeItsSheetCloses() {
    // Nothing is created before the first result.
    let results = TrainedResults(directory:FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    #expect(!FinishedBake(took:.seconds(1)).asks(results))
    #expect(!FinishedBake(took:.seconds(5)).asks(results))
    var long = FinishedBake(took:.seconds(6))
    #expect(long.asks(results))
    #expect(!long.asks(nil))
    long.markExported()
    #expect(!long.asks(results))
}
