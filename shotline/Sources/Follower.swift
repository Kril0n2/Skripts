import CoreGraphics
import Foundation

// Directions use the phone's own axes: x to its right, y to its top, z out of the screen.

/// Turns a direction by what the gyroscope measured, so it keeps pointing at the same spot in the room.
func turned(_ v: SIMD3<Double>, by rate: SIMD3<Double>, for time: Double) -> SIMD3<Double> {
    let speed = (rate * rate).sum().squareRoot(), angle = -speed * time   // the room turns the opposite way to the phone
    guard speed > 1e-9 else { return v }
    let k = rate / speed
    let cross = SIMD3(k.y * v.z - k.z * v.y, k.z * v.x - k.x * v.z, k.x * v.y - k.y * v.x)
    return v * cos(angle) + cross * sin(angle) + k * ((k * v).sum() * (1 - cos(angle)))
}

/// How far the phone has turned since a moment.
struct Turn {
    private var x = SIMD3(1.0, 0, 0), y = SIMD3(0, 1.0, 0), z = SIMD3(0, 0, 1.0)

    mutating func add(_ rate: SIMD3<Double>, for time: Double) {
        x = turned(x, by: rate, for: time); y = turned(y, by: rate, for: time); z = turned(z, by: rate, for: time)
    }

    func apply(_ v: SIMD3<Double>) -> SIMD3<Double> { x * v.x + y * v.y + z * v.z }
}

/// Converts between points on the preview and directions from the camera.
struct Lens {
    var focal: Double        // in preview points
    var center: CGPoint
    var isFront: Bool        // the front camera looks out of the screen, and its preview is mirrored

    func direction(of p: CGPoint) -> SIMD3<Double> {
        SIMD3(Double(p.x - center.x) / focal, -Double(p.y - center.y) / focal, isFront ? 1 : -1)
    }

    /// Nil once it's beside or behind the camera.
    func point(of v: SIMD3<Double>) -> CGPoint? {
        let depth = isFront ? v.z : -v.z
        guard depth > 0.15 * (v * v).sum().squareRoot() else { return nil }
        return CGPoint(x: center.x + CGFloat(v.x / depth * focal), y: center.y - CGFloat(v.y / depth * focal))
    }
}

/// Keeps the box on its spot. The gyroscope carries it, and what the camera sees makes small corrections.
/// Image tracking alone can cling to the screen in the dark or on plain walls while still claiming to be sure.
struct Follower {
    private(set) var aim: SIMD3<Double>          // where the box is now
    private var trusted: SIMD3<Double>           // the same, without corrections that haven't proved themselves
    private var start: (carried: CGPoint, seen: CGPoint)?

    init(_ direction: SIMD3<Double>) { aim = direction; trusted = direction }

    mutating func turn(_ rate: SIMD3<Double>, for time: Double) {
        aim = turned(aim, by: rate, for: time)
        trusted = turned(trusted, by: rate, for: time)
    }

    /// Takes in where image tracking puts the box. False means it isn't following and needs a fresh start.
    mutating func saw(_ seen: CGPoint, through lens: Lens) -> Bool {
        guard let now = lens.point(of: aim), let carried = lens.point(of: trusted) else { start = nil; return false }
        guard let start else { self.start = (carried, seen); return true }
        let expected = CGSize(width: carried.x - start.carried.x, height: carried.y - start.carried.y)
        let moved = CGSize(width: seen.x - start.seen.x, height: seen.y - start.seen.y)
        let distance = hypot(expected.width, expected.height)
        if distance > 24 {
            let share = (expected.width * moved.width + expected.height * moved.height) / (distance * distance)
            guard share > 0.6, share < 1.6 else { return reject() }
            trusted = aim
            self.start = nil
        }
        let off = CGSize(width: seen.x - now.x, height: seen.y - now.y)
        guard hypot(off.width, off.height) < 90 else { return reject() }
        aim = lens.direction(of: CGPoint(x: now.x + off.width * 0.2, y: now.y + off.height * 0.2))
        return true
    }

    private mutating func reject() -> Bool {
        aim = trusted
        start = nil
        return false
    }
}
