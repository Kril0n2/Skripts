import CoreImage
import Vision

/// Picks the best of a few photos taken in a row: sharp, with good faces and open eyes.
enum BestFrame {
    static func pick(_ photos: [Data]) -> Int {
        guard photos.count > 1 else { return 0 }
        var sharp: [Double] = [], faces: [Double] = [], eyes: [Double] = []
        for data in photos {
            guard let image = Renderer.load(data).map({ Renderer.thumbnail($0, longSide: 1600) }) else {
                sharp.append(0); faces.append(0); eyes.append(0); continue
            }
            let people = look(at: image)
            sharp.append(sharpness(of: image)); faces.append(people.quality); eyes.append(people.eyes)
        }
        return choose(sharp: sharp, faces: faces, eyes: eyes)
    }

    /// Everything is compared with the best of the set, so nothing depends on the scene. Ties go to the first.
    static func choose(sharp: [Double], faces: [Double], eyes: [Double]) -> Int {
        func share(_ list: [Double], _ i: Int) -> Double {
            let top = list.max() ?? 0
            return top > 0 ? list[i] / top : 1
        }
        let scores = sharp.indices.map { share(sharp, $0) + 0.8 * share(faces, $0) + 1.2 * min(share(eyes, $0) / 0.7, 1) }
        var best = 0
        for i in scores.indices where scores[i] > scores[best] + 0.02 { best = i }
        return best
    }

    /// How crisp the crispest quarter is, so a soft background doesn't count against a photo.
    static func sharpness(of image: CIImage) -> Double {
        let w = Int(image.extent.width), h = Int(image.extent.height)
        guard w > 40, h > 40 else { return 0 }
        var px = [UInt8](repeating: 0, count: w * h * 4)
        Renderer.context.render(image, toBitmap: &px, rowBytes: w * 4, bounds: CGRect(x: 0, y: 0, width: w, height: h),
                                format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        let across = 8, down = 8
        var sums = [Double](repeating: 0, count: across * down), counts = sums
        px.withUnsafeBufferPointer { p in
            for y in 1..<(h - 1) {
                for x in 1..<(w - 1) {
                    let i = (y * w + x) * 4 + 1   // green stands in for brightness
                    let edge = 4 * Int(p[i]) - Int(p[i - 4]) - Int(p[i + 4]) - Int(p[i - w * 4]) - Int(p[i + w * 4])
                    let tile = (y * down / h) * across + x * across / w
                    sums[tile] += Double(edge * edge); counts[tile] += 1
                }
            }
        }
        let tiles = sums.indices.map { sums[$0] / max(counts[$0], 1) }.sorted(by: >).prefix(tiles(across * down))
        return (tiles.reduce(0, +) / Double(tiles.count)).squareRoot()
    }

    private static func tiles(_ all: Int) -> Int { max(all / 4, 1) }

    /// Vision's own score for comparing shots of the same people, and how open the most closed eyes are.
    private static func look(at image: CIImage) -> (quality: Double, eyes: Double) {
        let quality = VNDetectFaceCaptureQualityRequest(), landmarks = VNDetectFaceLandmarksRequest()
        let handler = VNImageRequestHandler(ciImage: image)
        for r in [quality, landmarks] as [VNRequest] { try? handler.perform([r]) }
        let scores = (quality.results ?? []).compactMap(\.faceCaptureQuality).map(Double.init)
        let open = (landmarks.results ?? []).filter { $0.boundingBox.height > 0.05 }.compactMap { face -> Double? in
            let both = [face.landmarks?.leftEye, face.landmarks?.rightEye].compactMap { $0 }.map { eye -> Double in
                let points = eye.pointsInImage(imageSize: image.extent.size), xs = points.map(\.x), ys = points.map(\.y)
                guard let l = xs.min(), let r = xs.max(), let b = ys.min(), let t = ys.max(), r > l else { return 0 }
                return Double((t - b) / (r - l))
            }
            return both.isEmpty ? nil : both.reduce(0, +) / Double(both.count)
        }
        return (scores.isEmpty ? 0 : scores.reduce(0, +) / Double(scores.count), open.min() ?? 0)
    }
}
