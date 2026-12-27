import CoreMotion

/// How the phone is held: level with the ground, and which way the camera points.
final class Tilt: ObservableObject {
    @Published var degrees: Double?                     // off level, nil when there's no horizon
    /// 60 times a second: how fast the phone turns (radians a second), for how long, and the camera's direction in the room.
    var onMove: ((SIMD3<Double>, Double, SIMD3<Double>) -> Void)?
    private var last: TimeInterval?
    private let motion = CMMotionManager()

    func start() {
        guard motion.isDeviceMotionAvailable, !motion.isDeviceMotionActive else { return }
        motion.deviceMotionUpdateInterval = 1 / 60
        motion.startDeviceMotionUpdates(to: .main) { [weak self] m, _ in
            guard let self, let m else { return }
            let g = m.gravity, r = m.attitude.rotationMatrix
            // Pointing almost straight up or down, there is no horizon.
            let turn = atan2(g.x, -g.y) * 180 / .pi
            let level = abs(g.z) > 0.9 ? nil : turn.remainder(dividingBy: 90)
            // Redraw the line only when it visibly moves.
            if (level == nil) != (degrees == nil) || abs((level ?? 0) - (degrees ?? 0)) > 0.15 { degrees = level }
            // Only the direction counts: turning the phone sideways still points at the same thing.
            let time = min(max(m.timestamp - (last ?? m.timestamp), 0), 0.25)
            last = m.timestamp
            onMove?(SIMD3(m.rotationRate.x, m.rotationRate.y, m.rotationRate.z), time, SIMD3(r.m31, r.m32, r.m33))
        }
    }

    func stop() { motion.stopDeviceMotionUpdates(); last = nil }
}
