import Foundation
import Testing
@testable import StudioKit

// This file is the same in every studio that trains.

@MainActor private final class Worker: RunningTraining {
    var isTraining = true
    var stops = 0
    func stopTraining() { stops += 1; isTraining = false }
}

@MainActor private final class Answers: TrainingQuestions {
    var answers: [Bool]
    var asked = [TrainingQuestion]()
    var before: () -> Void = {}
    init(_ answers: Bool...) { self.answers = answers }
    func mayStop(_ question: TrainingQuestion) async -> Bool {
        asked.append(question)
        before()
        return answers.isEmpty ? false : answers.removeFirst()
    }
}

private final class Window {}

private func shelf(at folder: URL? = nil) -> TrainedResults {
    TrainedResults(directory:folder ?? FileManager.default.temporaryDirectory.appendingPathComponent("training-guard-" + UUID().uuidString),
                   discard:{ _ in })
}

@Test @MainActor func trainingStopsOnlyAfterAYes() async {
    let results = shelf(), guardian = TrainingGuard(results:{ results }), window = Window(), other = Window()
    let worker = Worker(), second = Worker()
    guardian.began(worker,in:window)
    guardian.began(second,in:other)
    #expect(guardian.asks(in:window) && !guardian.asks(in:Window()))
    #expect(await !guardian.allows(.replaceInput,in:window,asking:Answers(false)))
    #expect(worker.isTraining)
    let yes = Answers(true)
    #expect(await guardian.allows(.replaceInput,in:window,asking:yes))
    #expect(yes.asked.map(\.trainings) == [1] && yes.asked.first?.cause == .replaceInput)
    #expect(worker.stops == 1 && second.isTraining && !guardian.asks(in:window))
    // Nothing runs here any more, so nothing asks.
    #expect(await guardian.allows(.replaceInput,in:window,asking:Answers()))
}

@Test @MainActor func nothingAsksWithoutAStore() async {
    let guardian = TrainingGuard(results:{ nil }), window = Window(), worker = Worker(), answers = Answers()
    guardian.began(worker,in:window)
    #expect(!guardian.asks(in:window))
    #expect(await guardian.allows(.quit,asking:answers))
    #expect(guardian.quit(waits:true,asking:answers) { _ in } == .now)
    #expect(answers.asked.isEmpty && worker.isTraining)
}

@Test @MainActor func shortTrainingIsAskedAboutLater() {
    let results = shelf(), start = ContinuousClock.now, window = Window(), worker = Worker()
    var time = start
    let guardian = TrainingGuard(results:{ results },now:{ time })
    guardian.began(worker,in:window,asksAfter:.seconds(5))
    #expect(!guardian.asks(in:window))
    time = start + .seconds(5)
    #expect(guardian.asks(in:window))
}

@Test @MainActor func viewsLearnWhenAShortTrainingIsDue() async {
    let results = shelf(), guardian = TrainingGuard(results:{ results }), window = Window(), worker = Worker()
    guardian.began(worker,in:window,asksAfter:.milliseconds(50))
    let (changes,signal) = AsyncStream<Void>.makeStream()
    withObservationTracking { _ = guardian.asks(in:window) } onChange: { signal.yield(); signal.finish() }
    for await _ in changes { break }
    await Task.yield()
    #expect(guardian.asks(in:window))
}

@Test @MainActor func quittingWaitsForTheAnswer() async {
    let results = shelf(), guardian = TrainingGuard(results:{ results }), worker = Worker()
    guardian.began(worker,in:Window())
    func quit(_ waits: Bool,_ answers: Answers) async -> (TrainingGuard.QuitReply,Bool) {
        var reply = TrainingGuard.QuitReply.now
        let agreed = await withCheckedContinuation { done in
            reply = guardian.quit(waits:waits,asking:answers) { quits in
                // The request that `finished` makes passes, and no other one after it.
                if quits, !waits { #expect(guardian.quit(waits:false,asking:Answers()) { _ in } == .now) }
                done.resume(returning:quits)
            }
        }
        return (reply,agreed)
    }
    let no = await quit(true,Answers(false))
    #expect(no.0 == .later && !no.1 && worker.isTraining)
    let yes = await quit(false,Answers(true))
    #expect(yes.0 == .cancel && yes.1 && !worker.isTraining)
}

@Test @MainActor func quittingAsksAboutAResultThatCannotBeSaved() async throws {
    // A file where the folder belongs.
    let blocked = FileManager.default.temporaryDirectory.appendingPathComponent("training-guard-" + UUID().uuidString)
    try Data().write(to:blocked)
    defer { try? FileManager.default.removeItem(at:blocked) }
    let results = shelf(at:blocked), guardian = TrainingGuard(results:{ results }), worker = Worker()
    guardian.began(worker,in:Window())
    let answers = Answers(true,false)
    // The training ends with a result while the question is open.
    answers.before = { [weak worker] in
        guard worker?.isTraining == true else { return }
        results.store(Data([1]),key:TrainedResults.key("test",[]),name:"Arm",seconds:1)
        worker?.isTraining = false
    }
    #expect(await !guardian.allows(.quit,asking:answers))
    #expect(answers.asked.map(\.trainings) == [1,0])
    #expect(answers.asked.last?.unsaved == ["Arm"] && answers.asked.last?.problem != nil)
}
