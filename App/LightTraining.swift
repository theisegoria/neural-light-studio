import Observation
import StudioKit

/// The training of one window, as far as the questions before closing and quitting need to know it.
@MainActor @Observable final class LightTraining: RunningTraining {
    private(set) var isTraining = false
    @ObservationIgnored private var stop: (() -> Void)?

    /// The editor also trains by itself after every change. Until such a training has run for five seconds, hardly
    /// anything can be lost, and nobody should have to answer a question about it.
    func began(in document: StudioDocument, byPerson: Bool, stop: @escaping () -> Void) {
        isTraining = true
        self.stop = stop
        TrainingGuard.shared.began(self,in:document,asksAfter:byPerson ? .zero : .seconds(5))
    }

    func ended() {
        isTraining = false
        stop = nil
    }

    func stopTraining() {
        stop?()
        ended()
    }
}
