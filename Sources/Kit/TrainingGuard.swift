import Foundation
import Observation

/// A training that runs now and can be stopped.
@MainActor public protocol RunningTraining: AnyObject {
    /// False once the training has ended and its project knows how.
    var isTraining: Bool { get }
    func stopTraining()
}

/// What to ask before something ends a training or loses its result.
public struct TrainingQuestion: Equatable, Sendable {
    public enum Cause: Sendable {
        case quit
        /// The project gets another mesh, room or set of clips.
        case replaceInput
        /// An undo or a restored version has already changed the input. Here the training can go on: its result is
        /// kept with the inputs it was started with.
        case inputChanged
    }
    public let cause: Cause
    /// How many trainings would stop.
    public let trainings: Int
    /// Finished results that could not be saved, by name. Only for quitting.
    public let unsaved: [String]
    public let problem: String?
}

/// The questions, so tests can answer them without a window.
@MainActor public protocol TrainingQuestions {
    /// True to stop the training and go on with what caused the question.
    func mayStop(_ question: TrainingQuestion) async -> Bool
}

/// Knows which trainings run, and asks before one is stopped. It asks nothing while `TrainedResults.current` is nil.
/// This file is the same in every studio that trains.
@MainActor @Observable public final class TrainingGuard {
    public static let shared = TrainingGuard()

    private struct Run {
        weak var training: (any RunningTraining)?
        weak var owner: AnyObject?
        let started: ContinuousClock.Instant
        let asksAfter: Duration
        /// Told to stop, and not to be asked about again while it winds down.
        var stopping = false
    }
    private var runs = [Run]()
    /// Changes when a short training has run long enough to be asked about, so that views ask again.
    private var due = 0
    @ObservationIgnored private let results: () -> TrainedResults?
    @ObservationIgnored private let now: () -> ContinuousClock.Instant
    /// The longest to wait for a stopped training to end.
    @ObservationIgnored private let patience: Duration
    @ObservationIgnored private var isAsking = false
    @ObservationIgnored private var isAgreed = false

    public init(results: @escaping () -> TrainedResults? = { .current }, patience: Duration = .seconds(10),
                now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.results = results
        self.patience = patience
        self.now = now
    }

    /// Call it when a training starts. `owner` is its document. `asksAfter` is for short trainings that the app
    /// starts by itself: nobody is asked before they have run that long. The end needs no call.
    public func began(_ training: any RunningTraining, in owner: AnyObject, asksAfter: Duration = .zero) {
        runs.removeAll { $0.training == nil || $0.training === training || $0.training?.isTraining == false }
        runs.append(Run(training:training,owner:owner,started:now(),asksAfter:asksAfter))
        if asksAfter > .zero {
            Task {
                try? await Task.sleep(for:asksAfter)
                due += 1
            }
        }
    }

    private func running(in owner: AnyObject?) -> [any RunningTraining] {
        guard results() != nil else { return [] }
        let time = now()
        _ = due
        return runs.filter { !$0.stopping && (owner == nil || $0.owner === owner) && time-$0.started >= $0.asksAfter }
            .compactMap(\.training).filter(\.isTraining)
    }

    /// Whether closing this document, or giving it another input, has to ask first.
    public func asks(in owner: AnyObject) -> Bool { !running(in:owner).isEmpty }

    public func stop(in owner: AnyObject) {
        stop(running(in:owner))
    }

    private func stop(_ trainings: [any RunningTraining]) {
        for i in runs.indices where trainings.contains(where:{ $0 === runs[i].training }) { runs[i].stopping = true }
        for training in trainings where training.isTraining { training.stopTraining() }
    }

    /// Asks if there is a reason to, stops the trainings and waits for their end. True when the step may go on.
    /// Without an owner it is about every document.
    public func allows(_ cause: TrainingQuestion.Cause, in owner: AnyObject? = nil, asking questions: any TrainingQuestions) async -> Bool {
        var given = Set<String>()
        while true {
            let trainings = running(in:owner)
            // A training that ended while it was asked about may have left a result that can't be saved.
            let store = cause == .quit ? results() : nil
            let unsaved = store?.saveUnsaved() == false ? store?.unsaved.filter { !given.contains($0.key) } ?? [] : []
            guard !trainings.isEmpty || !unsaved.isEmpty else { return true }
            let question = TrainingQuestion(cause:cause,trainings:trainings.count,unsaved:unsaved.map(\.name),
                                            problem:unsaved.isEmpty ? nil : store?.problem)
            guard await questions.mayStop(question) else { return false }
            given.formUnion(unsaved.map(\.key))
            stop(trainings)
            let start = ContinuousClock.now
            while trainings.contains(where:{ $0.isTraining }), ContinuousClock.now-start < patience {
                try? await Task.sleep(for:.milliseconds(20))
            }
        }
    }

    public enum QuitReply: Sendable { case now, later, cancel }

    /// The answer to one request to quit. With `waits` the request stays open until `finished` hears the answer.
    /// Without it, the request is called off, and `finished(true)` has to quit again, which then passes at once.
    public func quit(waits: Bool, asking questions: any TrainingQuestions, finished: @escaping @MainActor (Bool) -> Void) -> QuitReply {
        guard !isAgreed else { return .now }
        guard !isAsking else { return .cancel }
        guard !running(in:nil).isEmpty || results()?.saveUnsaved() == false else { return .now }
        isAsking = true
        Task {
            let quits = await allows(.quit,asking:questions)
            isAsking = false
            isAgreed = quits && !waits
            finished(quits)
            isAgreed = false
        }
        return waits ? .later : .cancel
    }
}
