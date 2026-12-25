import CoreMotion

/// How the phone is held: level with the ground, and which way the camera points.
final class Tilt: ObservableObject {
    @Published var degrees: Double?                     // off level, nil when there's no horizon
    var onAim: ((SIMD3<Double>) -> Void)?               // the camera's direction in the room, 15 times a second
    private let motion = CMMotionManager()

    func start() {
        guard motion.isDeviceMotionAvailable, !motion.isDeviceMotionActive else { return }
        motion.deviceMotionUpdateInterval = 1 / 15
        motion.startDeviceMotionUpdates(to: .main) { [weak self] m, _ in
            guard let self, let m else { return }
            let g = m.gravity, r = m.attitude.rotationMatrix
            // Pointing almost straight up or down, there is no horizon.
            let turn = atan2(g.x, -g.y) * 180 / .pi
            degrees = abs(g.z) > 0.9 ? nil : turn.remainder(dividingBy: 90)
            // Only the direction counts: turning the phone sideways still points at the same thing.
            onAim?(SIMD3(r.m31, r.m32, r.m33))
        }
    }

    func stop() { motion.stopDeviceMotionUpdates() }
}
