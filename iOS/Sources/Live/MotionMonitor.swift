import CoreMotion
import Foundation

/// Reads gravity for the level indicator and rotation rate for the tripod check.
@MainActor final class MotionMonitor {
    private let manager = CMMotionManager()
    private var quietSince: Date?
    var isAvailable: Bool { manager.isDeviceMotionAvailable }

    /// Degrees the camera's horizon is rolled away from level, for a phone on its side or upright.
    static func tilt(gravity: SIMD3<Double>) -> Double {
        let roll = atan2(gravity.x, gravity.y) * 180 / .pi
        // Level is any multiple of 90°: portrait or either landscape.
        let nearest = (roll / 90).rounded() * 90
        return abs(roll - nearest)
    }

    /// Steady means rotation below 0.02 rad/s and acceleration below 0.02 g for one second.
    static func isQuiet(rotation: SIMD3<Double>, acceleration: SIMD3<Double>) -> Bool {
        (rotation * rotation).sum().squareRoot() < 0.02 && (acceleration * acceleration).sum().squareRoot() < 0.02
    }

    func start(_ update: @escaping @MainActor (_ tilt: Double, _ steady: Bool) -> Void) {
        guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
        manager.deviceMotionUpdateInterval = 0.1
        manager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
            guard let motion else { return }
            let gravity = SIMD3(motion.gravity.x, motion.gravity.y, motion.gravity.z)
            let rotation = SIMD3(motion.rotationRate.x, motion.rotationRate.y, motion.rotationRate.z)
            let acceleration = SIMD3(motion.userAcceleration.x, motion.userAcceleration.y, motion.userAcceleration.z)
            MainActor.assumeIsolated {
                guard let self else { return }
                if Self.isQuiet(rotation: rotation, acceleration: acceleration) {
                    if self.quietSince == nil { self.quietSince = Date() }
                } else { self.quietSince = nil }
                let steady = self.quietSince.map { Date().timeIntervalSince($0) >= 1 } ?? false
                update(Self.tilt(gravity: gravity), steady)
            }
        }
    }

    func stop() {
        manager.stopDeviceMotionUpdates()
        quietSince = nil
    }
}
