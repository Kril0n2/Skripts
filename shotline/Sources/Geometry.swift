import CoreGraphics
import Foundation

/// Pure framing maths. "Normalized" rects are 0...1 with a top-left origin.
enum Geometry {
    /// Where the camera image lands when it aspect-fills the preview.
    private static func filled(source: CGSize, view: CGSize) -> CGRect {
        let scale = max(view.width / source.width, view.height / source.height)
        let size = CGSize(width: source.width * scale, height: source.height * scale)
        return CGRect(x: (view.width - size.width) / 2, y: (view.height - size.height) / 2,
                      width: size.width, height: size.height)
    }

    static func viewRect(normalized r: CGRect, source: CGSize, view: CGSize) -> CGRect {
        let f = filled(source: source, view: view)
        return CGRect(x: f.minX + r.minX * f.width, y: f.minY + r.minY * f.height,
                      width: r.width * f.width, height: r.height * f.height)
    }

    static func normalizedRect(view r: CGRect, source: CGSize, view: CGSize) -> CGRect {
        let f = filled(source: source, view: view)
        return CGRect(x: (r.minX - f.minX) / f.width, y: (r.minY - f.minY) / f.height,
                      width: r.width / f.width, height: r.height / f.height)
    }

    /// Vision uses a bottom-left origin. The flip is its own inverse.
    static func flipped(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: 1 - r.maxY, width: r.width, height: r.height)
    }

    /// A box with a fixed aspect (width / height) dragged from `anchor` towards `point`, kept in bounds.
    static func box(anchor: CGPoint, to point: CGPoint, aspect: CGFloat, in view: CGSize, minWidth: CGFloat = 22) -> CGRect {
        let right = point.x >= anchor.x, down = point.y >= anchor.y
        let roomX = right ? view.width - anchor.x : anchor.x
        let roomY = down ? view.height - anchor.y : anchor.y
        let wanted = max(abs(point.x - anchor.x), abs(point.y - anchor.y) * aspect, minWidth)
        let w = max(0, min(wanted, roomX, roomY * aspect)), h = w / aspect
        return CGRect(x: right ? anchor.x : anchor.x - w, y: down ? anchor.y : anchor.y - h, width: w, height: h)
    }

    /// The smallest box of the given aspect around `rect`, with breathing room, kept in bounds.
    static func box(around rect: CGRect, aspect: CGFloat, in view: CGSize, padding: CGFloat = 1.25) -> CGRect {
        let w = min(max(rect.width, rect.height * aspect) * padding, view.width * 0.9, view.height * 0.9 * aspect)
        let box = CGRect(x: rect.midX - w / 2, y: rect.midY - w / aspect / 2, width: w, height: w / aspect)
        return moved(box, by: .zero, in: view)
    }

    static func moved(_ box: CGRect, by d: CGSize, in view: CGSize) -> CGRect {
        CGRect(x: min(max(box.minX + d.width, 0), view.width - box.width),
               y: min(max(box.minY + d.height, 0), view.height - box.height),
               width: box.width, height: box.height)
    }

    /// The zoom at which `box` fills the frame.
    static func targetZoom(current: CGFloat, box: CGSize, view: CGSize, max limit: CGFloat) -> CGFloat {
        min(current * min(view.width / box.width, view.height / box.height), limit)
    }

    /// Zooming magnifies aiming error, so the tolerance shrinks with the box.
    static func isAligned(center: CGPoint, box: CGSize, view: CGSize) -> Bool {
        hypot(center.x - view.width / 2, center.y - view.height / 2) < max(box.width * 0.22, 4)
    }

    /// Which way to move the phone so `center` reaches the middle.
    static func direction(center: CGPoint, box: CGSize, view: CGSize) -> String {
        if isAligned(center: center, box: box, view: view) { return "Centered. Hold it there…" }
        let dx = center.x - view.width / 2, dy = center.y - view.height / 2
        let side = dx > 0 ? "right" : "left", way = dy > 0 ? "down" : "up"
        if abs(dy) < abs(dx) / 2 { return "Move your phone \(side)" }
        if abs(dx) < abs(dy) / 2 { return "Move your phone \(way)" }
        return "Move your phone \(side) & \(way)"
    }

    /// True once the camera points so far from where it was aimed that the subject has left the picture.
    static func hasTurnedAway(from old: SIMD3<Double>, to new: SIMD3<Double>, zoom: CGFloat) -> Bool {
        let angle = acos(min(max((old * new).sum(), -1), 1)) * 180 / .pi
        // At 1x the picture reaches about 27 degrees to each side. Very long zooms get some slack for shaky hands.
        let reach = atan(0.51 / Double(zoom)) * 180 / .pi
        return angle > max(reach * 0.9, 5)
    }

    static func nearestPreset(to zoom: CGFloat, in presets: [CGFloat]) -> CGFloat? {
        presets.min { abs(log2($0 / zoom)) < abs(log2($1 / zoom)) }
    }

    /// Centred crop. The portrait aspect is turned over for photos taken sideways.
    static func centerCrop(_ extent: CGRect, portraitAspect: CGFloat) -> CGRect {
        let aspect = extent.width > extent.height ? 1 / portraitAspect : portraitAspect
        let w = min(extent.width, extent.height * aspect), h = w / aspect
        return CGRect(x: extent.midX - w / 2, y: extent.midY - h / 2, width: w, height: h).integral.intersection(extent)
    }
}
