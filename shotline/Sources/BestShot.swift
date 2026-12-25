import CoreImage
import Vision

/// Finds the best photo hiding inside a wider frame, using Apple's on-device photo-quality model.
enum BestShot {
    struct Subject { var rect: CGRect; var weight: Double }
    struct Result { var crop: CGRect; var anchor: CGRect }   // anchor: the part worth tracking

    /// Rects are normalized with a top-left origin. `visible` is the part of the image on screen,
    /// `aspect` is width / height of the photo, `zoomRoom` is how much further the camera can zoom.
    static func find(in image: CIImage, visible: CGRect, aspect: CGFloat, zoomRoom: CGFloat, budget: TimeInterval = 1.2) -> Result? {
        let size = image.extent.size
        let area = scaled(visible.intersection(CGRect(x: 0, y: 0, width: 1, height: 1)), by: size)
        let scene = look(at: image)
        let found = scene.subjects.map { Subject(rect: scaled($0.rect, by: size), weight: $0.weight) }
            .filter { area.intersection($0.rect).width > 0 }
        let unit = CGSize(width: 1 / size.width, height: 1 / size.height)

        // Rank everything by the cheap rules, then let the slow model judge only the leaders.
        let minWidth = area.width / max(zoomRoom, 1.2)
        let ranked = candidates(subjects: found.map(\.rect), in: area, aspect: aspect, minWidth: minWidth)
            .map { crop -> (crop: CGRect, score: Double) in
                let drawn = scene.attention.share(in: scaled(crop, by: unit))
                let share = Double(crop.width * crop.height / (area.width * area.height))
                return (crop, composition(crop, subjects: found, area: area) + 0.3 * (drawn - 0.5 * share))
            }
            .sorted { $0.score > $1.score }
        let start = Date()
        var best: (crop: CGRect, score: Double)?
        for c in ranked.prefix(14) {
            if best != nil, Date().timeIntervalSince(start) > budget { break }
            let total = c.score + 0.5 * appeal(of: cut(c.crop, from: image))
            if total > best?.score ?? -.infinity { best = (c.crop, total) }
        }
        guard let crop = best?.crop else { return nil }
        let inside = found.filter { crop.contains($0.rect) }.max { $0.weight < $1.weight }?.rect
        let anchor = inside ?? crop.insetBy(dx: crop.width * 0.2, dy: crop.height * 0.2)
        return Result(crop: scaled(crop, by: unit), anchor: scaled(anchor, by: unit))
    }

    /// Crops that put each subject at several sizes on the centre and thirds, then a general sweep.
    static func candidates(subjects: [CGRect], in area: CGRect, aspect: CGFloat, minWidth: CGFloat) -> [CGRect] {
        var out: [CGRect] = []
        let widest = min(area.width, area.height * aspect)
        func add(width: CGFloat, center: CGPoint) {
            let w = min(max(width, minWidth), widest * 0.92), h = w / aspect
            let r = CGRect(x: min(max(center.x - w / 2, area.minX), area.maxX - w),
                           y: min(max(center.y - h / 2, area.minY), area.maxY - h), width: w, height: h)
            let isNew = !out.contains { abs($0.midX - r.midX) + abs($0.midY - r.midY) + abs($0.width - r.width) < r.width * 0.08 }
            if isNew { out.append(r) }
        }
        // A group can be a better picture than any one of its members.
        let group = subjects.count > 1 ? [subjects.dropFirst().reduce(subjects[0]) { $0.union($1) }] : []
        for s in subjects + group {
            for fill in [0.55, 0.75, 0.35] as [CGFloat] {
                let w = max(s.width, s.height * aspect) / fill, h = w / aspect
                for (x, y) in [(0.5, 0.5), (1 / 3, 0.5), (2 / 3, 0.5), (0.5, 0.6), (1 / 3, 0.6), (2 / 3, 0.6)] as [(CGFloat, CGFloat)] {
                    add(width: w, center: CGPoint(x: s.midX + (0.5 - x) * w, y: s.midY + (0.5 - y) * h))
                }
            }
        }
        for scale in [0.6, 0.42] as [CGFloat] {
            for y in [0.5, 0.25, 0.75] as [CGFloat] {
                for x in [0.5, 0.25, 0.75] as [CGFloat] {
                    add(width: widest * scale, center: CGPoint(x: area.minX + area.width * x, y: area.minY + area.height * y))
                }
            }
        }
        return out
    }

    /// A photo is about one thing: rewards the best whole, well-sized subject, with a little extra for company.
    /// Punishes cutting subjects off, framing that barely changes anything, and crops too small to look sharp.
    static func composition(_ crop: CGRect, subjects: [Subject], area: CGRect) -> Double {
        var whole: [Double] = [], cuts: [Double] = []
        for s in subjects {
            let overlap = crop.intersection(s.rect)
            let inside = overlap.isNull ? 0 : Double(overlap.width * overlap.height / (s.rect.width * s.rect.height))
            if inside > 0.99 {
                let fill = Double(max(s.rect.width / crop.width, s.rect.height / crop.height))
                whole.append(s.weight * (1 - min(abs(fill - 0.6) / 0.6, 1)))
            } else {
                cuts.append(s.weight * min(1, inside * 2, (1 - inside) * 4))
            }
        }
        let main = whole.max() ?? 0
        let company = whole.reduce(0, +) - main
        // With a whole subject in the shot, a clipped neighbour is only background.
        let cutCost = cuts.reduce(0, +) * (main > 0.08 ? 0.45 : 1.5)
        let share = Double(crop.width / min(area.width, area.height * crop.width / crop.height))
        return 1.5 * main + 0.15 * company - cutCost - 0.9 * max(0, share - 0.55)
            - 0.12 * max(0, log2(Double(area.width / crop.width) / 8))
    }

    /// -1...1 from Vision's aesthetics model, or 0 where the model can't run.
    static func appeal(of image: CIImage) -> Double {
        let small = Renderer.thumbnail(image, longSide: 384)
        let request = VNCalculateImageAestheticsScoresRequest()
        try? VNImageRequestHandler(ciImage: small).perform([request])
        return Double(request.results?.first?.overallScore ?? 0)
    }

    static func look(at image: CIImage) -> (subjects: [Subject], attention: Attention) {
        let animals = VNRecognizeAnimalsRequest()
        let faces = VNDetectFaceRectanglesRequest()
        let people = VNDetectHumanRectanglesRequest()
        people.upperBodyOnly = false
        let salient = VNGenerateObjectnessBasedSaliencyImageRequest()
        let eye = VNGenerateAttentionBasedSaliencyImageRequest()
        let handler = VNImageRequestHandler(ciImage: image)
        let cutouts = VNGenerateForegroundInstanceMaskRequest()
        for r in [animals, faces, people, salient, eye, cutouts] as [VNRequest] { try? handler.perform([r]) }

        func top(_ rects: [CGRect]?, _ count: Int, _ weight: Double) -> [Subject] {
            let area = { (r: CGRect) -> CGFloat in r.width * r.height }
            let usable: [CGRect] = (rects ?? []).map { Geometry.flipped($0) }.filter { area($0) < 0.5 && $0.width > 0.01 }
            let largest: [CGRect] = usable.sorted { area($0) > area($1) }
            return largest.prefix(count).map { Subject(rect: $0, weight: weight) }
        }
        let heads = top(faces.results?.map(\.boundingBox), 2, 0.4).map {
            Subject(rect: $0.rect.insetBy(dx: -$0.rect.width * 0.4, dy: -$0.rect.height * 0.4), weight: $0.weight)
        }
        var all = top(animals.results?.map(\.boundingBox), 2, 0.4)
        all += heads
        all += top(cutouts.results?.first.map { boxes(in: $0.instanceMask) }, 3, 0.35)
        all += top(people.results?.map(\.boundingBox), 2, 0.3)
        all += top(salient.results?.first?.salientObjects?.map(\.boundingBox), 2, 0.2)
        // The attention map already counts in the ranking, so its box is only a fallback.
        if all.isEmpty { all += top(eye.results?.first?.salientObjects?.map(\.boundingBox), 1, 0.15) }
        return (distinct(all), Attention(eye.results?.first?.pixelBuffer))
    }

    /// Several detectors often report the same thing: keep it once, at its highest weight.
    static func distinct(_ all: [Subject]) -> [Subject] {
        var kept: [Subject] = []
        for s in all.sorted(by: { $0.weight > $1.weight }) {
            let isRepeat = kept.contains { k in
                let i = k.rect.intersection(s.rect)
                guard !i.isNull else { return false }
                let shared = i.width * i.height
                return shared / (k.rect.width * k.rect.height + s.rect.width * s.rect.height - shared) > 0.45
            }
            if !isRepeat { kept.append(s) }
        }
        return kept
    }

    /// Vision's map of where people look first.
    struct Attention {
        var values: [Float] = [], width = 0, height = 0

        init(_ map: CVPixelBuffer?) {
            guard let map, CVPixelBufferGetPixelFormatType(map) == kCVPixelFormatType_OneComponent32Float else { return }
            CVPixelBufferLockBaseAddress(map, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(map) else { return }
            width = CVPixelBufferGetWidth(map); height = CVPixelBufferGetHeight(map)
            for y in 0..<height {
                let row = (base + y * CVPixelBufferGetBytesPerRow(map)).assumingMemoryBound(to: Float.self)
                for x in 0..<width { values.append(max(row[x], 0)) }
            }
        }

        /// How much of the attention falls inside a normalized, top-left rect.
        func share(in r: CGRect) -> Double {
            let total = values.reduce(0, +)
            guard total > 0 else { return 0 }
            var inside: Float = 0
            for y in 0..<height {
                for x in 0..<width where r.contains(CGPoint(x: (CGFloat(x) + 0.5) / CGFloat(width), y: (CGFloat(y) + 0.5) / CGFloat(height))) {
                    inside += values[y * width + x]
                }
            }
            return Double(inside / total)
        }
    }

    /// Bounding boxes of the numbered subjects in a cut-out mask, in Vision coordinates.
    private static func boxes(in mask: CVPixelBuffer) -> [CGRect] {
        guard CVPixelBufferGetPixelFormatType(mask) == kCVPixelFormatType_OneComponent8 else { return [] }
        CVPixelBufferLockBaseAddress(mask, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(mask, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(mask)?.assumingMemoryBound(to: UInt8.self) else { return [] }
        let w = CVPixelBufferGetWidth(mask), h = CVPixelBufferGetHeight(mask), row = CVPixelBufferGetBytesPerRow(mask)
        var found: [UInt8: (x0: Int, y0: Int, x1: Int, y1: Int)] = [:]
        for y in 0..<h {
            for x in 0..<w {
                let id = base[y * row + x]
                guard id != 0 else { continue }
                let b = found[id] ?? (x, y, x, y)
                found[id] = (min(b.x0, x), min(b.y0, y), max(b.x1, x), max(b.y1, y))
            }
        }
        return found.values.map { b in
            let r = CGRect(x: CGFloat(b.x0) / CGFloat(w), y: CGFloat(b.y0) / CGFloat(h),
                           width: CGFloat(b.x1 - b.x0 + 1) / CGFloat(w), height: CGFloat(b.y1 - b.y0 + 1) / CGFloat(h))
            return Geometry.flipped(r)
        }
    }

    private static func scaled(_ r: CGRect, by s: CGSize) -> CGRect {
        CGRect(x: r.minX * s.width, y: r.minY * s.height, width: r.width * s.width, height: r.height * s.height)
    }

    /// Core Image counts y from the bottom.
    private static func cut(_ r: CGRect, from image: CIImage) -> CIImage {
        let e = image.extent
        let c = CGRect(x: e.minX + r.minX, y: e.maxY - r.maxY, width: r.width, height: r.height)
        return image.cropped(to: c).transformed(by: CGAffineTransform(translationX: -c.minX, y: -c.minY))
    }
}

/// Chooses the edits for the enhanced copy.
enum Enhancer {
    /// Apple's auto-enhance, light finishing, and a gentle colour look only when it scores higher.
    static func best(for image: CIImage, style: Look) -> Edits {
        var base = Edits()
        base.auto = 1
        base.sharpness = 0.25
        base.vignette = 0.12
        if style != .original { base.look = style; return base }

        let small = Renderer.thumbnail(image, longSide: 512)
        var best = (edits: base, score: BestShot.appeal(of: Renderer.render(small, base)) + 0.02)
        for look in [Look.cine, .honey, .sienna, .arctic, .dusk, .moss] {
            var e = base
            e.look = look; e.strength = 0.45
            let score = BestShot.appeal(of: Renderer.render(small, e))
            if score > best.score { best = (e, score) }
        }
        return best.edits
    }
}
