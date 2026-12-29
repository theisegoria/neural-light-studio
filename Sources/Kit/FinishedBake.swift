/// A finished bake that only its sheet holds, and whether closing the sheet has to ask about it.
public struct FinishedBake: Sendable {
    private let took: Duration
    public private(set) var isExported = false

    public init(took: Duration) { self.took = took }

    public mutating func markExported() { isExported = true }

    /// A short bake is quickly made again. Without `TrainedResults` the app only shows the editor, and nothing asks.
    public func asks(_ results: TrainedResults? = .current) -> Bool {
        results != nil && !isExported && took > keptAfter
    }
}
