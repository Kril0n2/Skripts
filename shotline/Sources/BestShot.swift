import CoreImage
import Vision

/// Finds the best photo hiding inside a wider frame, using Apple's on-device photo-quality model.
enum BestShot {
    struct Subject { var rect: CGRect; var weight: Double; var name = "", color = "" }
    /// Faces are never background: cutting one always costs, and more of them is a better group shot.
    static let faceWeight = 0.45
    /// Sometimes nearly everything in view is the best picture already.
    static let wholeView: CGFloat = 0.97
    /// Narrower than this share of the view is a distant detail.
    private static let detail: CGFloat = 0.3

    /// Something the scan recognised, for showing on screen. Normalized, top-left.
    struct Spotted { var rect: CGRect; var name: String }

    struct Result {
        var crop: CGRect
        var anchor: CGRect   // the part worth tracking
        var score = 0.0
        var sees = ""        // "Dog"
        var why = ""         // "Centered · fills the frame"
        var tip = ""         // shown once it's framed
        var move = ""        // "Crouch to its eye level": where to stand for a better one, when there's something to suggest
        var look: [Float] = []   // its fingerprint, for learning from a thumb up or down
        let id = UUID()
    }

    /// Up to three different shots, best first. Rects are normalized with a top-left origin.
    /// `visible` is the part of the image on screen, `aspect` is width / height of the photo,
    /// `zoomRoom` is how much further the camera can zoom, `pitch` how many degrees it points up (or down, below zero).
    static func find(in image: CIImage, visible: CGRect, aspect: CGFloat, zoomRoom: CGFloat, pitch: Double? = nil, taste: Taste = Taste(), budget: TimeInterval = 8, tries: Int = 90, only: [CGRect] = [],
                     trace: ((CGRect, [String: Double], Double) -> Void)? = nil, progress: (String) -> Void = { _ in }, spotted: ([Spotted]) -> Void = { _ in }) -> [Result] {
        let start = Date()
        let size = image.extent.size
        let area = scaled(visible.intersection(CGRect(x: 0, y: 0, width: 1, height: 1)), by: size)
        progress("Scanning the scene…")
        let scene = look(at: image), people = poses(in: image)
        let pixels = Pixels(image)
        let pops = pixels.pops().map { Subject(rect: $0.rect, weight: 0.3, color: $0.color) }
        // A plane in the sky or a boat at sea, if it's clearly something.
        let lone = Pixels(image, longSide: 400).loners().filter { r in
            let side = max(r.width * size.width, r.height * size.height) * 1.8
            let near = CGRect(x: r.midX * size.width - side / 2, y: r.midY * size.height - side / 2, width: side, height: side)
            return thing(in: cut(near.intersection(CGRect(origin: .zero, size: size)), from: image)) != nil
        }.map { Subject(rect: $0, weight: 0.35) }
        let everything = Array(distinct(scene.subjects + lone + pops + closeUps(of: image, havePeople: scene.subjects.contains { $0.name == "person" })).prefix(12))
        let named = names(of: everything, in: image, size: size)
        spotted(named)
        let loneRects = lone.map { scaled($0.rect, by: size) }
        let found = everything
            .map { Subject(rect: scaled($0.rect, by: size), weight: $0.weight, name: $0.name, color: $0.color) }
            .filter { area.intersection($0.rect).width > 0 }
        let lines = pixels.leadingLines(), horizon = pixels.horizon()
        // The most beautiful picture wins, whether or not there's anyone in it.
        let beauty = 1.35
        let unit = CGSize(width: 1 / size.width, height: 1 / size.height)
        let minWidth = area.width / max(zoomRoom, 1.2)

        func extent(_ r: CGRect) -> CGFloat { r.width * r.height }
        let inView: [CGRect] = found.map { $0.rect.intersection(area) }
        let big: CGRect? = inView.filter { extent($0) > 0.2 * extent(area) }.max { extent($0) < extent($1) }

        let seen = labels(of: image), isWild = isNature(seen)
        /// Every rule of composition, measured. What each is worth is in `weights`.
        func measures(_ crop: CGRect) -> [String: Double] {
            let small = scaled(crop, by: unit), layout = pixels.layout(in: small), symmetry = pixels.symmetry(in: small), light = pixels.light(in: small)
            var m = ["framed": composition(crop, subjects: found, area: area), "light": light.score,
                     "pattern": layout.pattern, "depth": layout.depth, "harmony": layout.harmony, "diagonal": layout.diagonal, "sides": layout.messySides]
            // The user likes landscapes moody, so strong colour earns nothing there.
            if isWild { m["mood"] = light.mood; m["light"] = light.score - 0.3 * light.color }
            // Where the eye goes: an empty patch of sky scores low here, however pretty.
            m["drawn"] = scene.attention.share(in: small)
            m["share"] = Double(crop.width * crop.height / (area.width * area.height))
            // Someone tiny in a big scene shows how big it is.
            m["tiny"] = hasTinyFigure(crop, in: found) ? 1 : 0
            m["odd"] = isOddGroup(crop, in: found, lone: loneRects) ? 1 : 0
            let main = found.filter { crop.contains($0.rect) && !isTooBig($0, in: area, aspect: aspect) }.max { $0.weight < $1.weight }
            if let main {
                m["placed"] = placement(of: main.rect, in: crop, symmetry: symmetry)
                // A small subject with nothing around it, which would otherwise only count as too small.
                m["space"] = layout.space * openness(around: main.rect, in: crop)
                m["standsOut"] = pixels.contrast(of: scaled(main.rect, by: unit))
            } else {
                m["symmetry"] = symmetry
                m["balance"] = layout.balance
            }
            // Cutting into the one big thing in view, like a plate or a car, unless something small in the shot clearly stands out.
            if let big { m["keepsBig"] = (Double(cover(of: big, by: crop)) - 1) * (1 - m["standsOut", default: 0]) }
            // A skyline or shore belongs on a third, not across the middle or along the edge.
            if let horizon, small.minY < horizon, small.maxY > horizon {
                let y = Double((horizon - small.minY) / small.height)
                m["horizon"] = nearness(min(abs(y - 0.36), abs(y - 0.64)), full: 0.05, none: 0.14) - nearness(min(y, 1 - y), full: 0.03, none: 0.12)
            }
            if let lines, follows(lines.point, in: small) { m["lines"] = lines.strength }
            m.merge(portrait(people, in: small, horizon: horizon)) { $1 }
            return m
        }
        func rules(_ crop: CGRect) -> Double { measures(crop).reduce(0) { $0 + $1.value * (weights[$1.key] ?? 0) } }
        // Compared with the whole view, so taste only says which part of it to pick.
        let wholeLook = Taste.look(of: cut(area, from: image))
        let direction = taste.direction
        func judged(_ crop: CGRect, _ rules: Double) -> Scored {
            let picture = Renderer.thumbnail(cut(crop, from: image), longSide: 384)
            let looks = appeal(of: picture)
            trace?(scaled(crop, by: unit), measures(crop), looks)
            let look = Taste.look(of: picture)
            let score = rules + beauty * looks + Taste.lean(look, from: wholeLook, along: direction) - 0.8 * taste.rejects(look)
            return Scored(crop: crop, score: score, looks: looks, look: look)
        }
        // For tuning: just score these framings.
        if !only.isEmpty { only.forEach { _ = judged(scaled($0, by: size), 0) }; return [] }
        func timeLeft(_ share: Double) -> Bool { Date().timeIntervalSince(start) < budget * share }

        // 1. The cheap rules rank everything; the photo-quality model then judges a varied set of leaders.
        let ranked = candidates(subjects: found.map(\.rect), in: area, aspect: aspect, minWidth: minWidth)
            .map { Scored(crop: $0, score: rules($0)) }.sorted { $0.score > $1.score }
        var pool: [Scored] = []
        progress("Comparing shots…")
        // Every third one tried is a distant detail, like a castle's towers. It only wins by looking best.
        func isDetail(_ crop: CGRect) -> Bool { crop.width < area.width * detail }
        var wide = different(ranked.filter { !isDetail($0.crop) }, overlap: 0.8, limit: tries * 2 / 3)[...]
        var tight = different(ranked.filter { isDetail($0.crop) }, overlap: 0.5, limit: tries / 3)[...]
        // Buildings and bridges: a bold slice of lines and colour can beat the whole thing, so try those as the details instead.
        let slicesWell = !found.contains { !$0.name.isEmpty && $0.weight >= 0.3 } && isStructure(seen, with: named.map { $0.name.lowercased() })
        func isSlice(_ crop: CGRect) -> Bool { crop.width > area.width * 0.3 && crop.width < area.width * 0.5 }
        func boldness(_ crop: CGRect, looks: Double) -> Double? {
            let small = scaled(crop, by: unit)
            return bold(pixels.layout(in: small), light: pixels.light(in: small).score, looks: looks)
        }
        if slicesWell {
            var slices: [Scored] = []
            for c in ranked where isSlice(c.crop) {
                if let b = boldness(c.crop, looks: 1) { slices.append(Scored(crop: c.crop, score: b)) }
            }
            // `judged` needs the ordinary rules back as the score.
            tight = different(slices.sorted { $0.score > $1.score }, overlap: 0.6, limit: tries / 3).map { Scored(crop: $0.crop, score: rules($0.crop)) }[...]
        }
        while let c = (pool.count % 3 == 2 ? tight.popFirst() ?? wide.popFirst() : wide.popFirst() ?? tight.popFirst()) {
            if !pool.isEmpty, !timeLeft(0.6) { break }
            pool.append(judged(c.crop, c.score))
        }

        progress("Checking light and color…")
        // 2. Nudge and resize the best few, keeping whatever scores higher.
        // Only one shot per person or pet, so the others show something else.
        func star(_ crop: CGRect) -> Int? {
            found.indices.filter { !found[$0].name.isEmpty && crop.contains(found[$0].rect) }.max { found[$0].weight < found[$1].weight }
        }
        var stars: Set<Int> = []
        let varied = pool.sorted { $0.score > $1.score }.filter { shot in
            guard let s = star(shot.crop) else { return true }
            return stars.insert(s).inserted
        }
        var finalists = different(varied, overlap: 0.35, limit: 3)
        for step in [0.12, 0.06, 0.03] as [CGFloat] {
            for i in finalists.indices {
                let from = finalists[i].crop
                for (dx, dy, grow) in [(-1, 0, 0), (1, 0, 0), (0, -1, 0), (0, 1, 0), (0, 0, -1), (0, 0, 1)] as [(CGFloat, CGFloat, CGFloat)] {
                    guard timeLeft(1) else { break }
                    let center = CGPoint(x: from.midX + dx * step * from.width, y: from.midY + dy * step * from.height)
                    let crop = fitted(width: from.width * (1 + grow * step), center: center, in: area, aspect: aspect, minWidth: minWidth)
                    let r = rules(crop)
                    // The model and the ratings can only add so much, so skip what cannot win.
                    guard r + beauty + 0.3 > finalists[i].score else { continue }
                    let tried = judged(crop, r)
                    if tried.score > finalists[i].score { finalists[i] = tried }
                }
            }
        }

        // The best slice of a structure, nudged the same way.
        var slice: (shot: Scored, bold: Double)?
        if slicesWell {
            for s in pool where isSlice(s.crop) {
                if taste.rejects(s.look) < 0.5, let b = boldness(s.crop, looks: s.looks), b > slice?.bold ?? 0 { slice = (s, b) }
            }
        }
        for step in [0.1, 0.05] as [CGFloat] {
            for (dx, dy, grow) in [(-1, 0, 0), (1, 0, 0), (0, -1, 0), (0, 1, 0), (0, 0, -1), (0, 0, 1)] as [(CGFloat, CGFloat, CGFloat)] {
                guard let now = slice, timeLeft(1.15) else { break }
                let from = now.shot.crop, center = CGPoint(x: from.midX + dx * step * from.width, y: from.midY + dy * step * from.height)
                let crop = fitted(width: from.width * (1 + grow * step), center: center, in: area, aspect: aspect, minWidth: minWidth)
                let tried = judged(crop, rules(crop))
                if isSlice(crop), taste.rejects(tried.look) < 0.5, let b = boldness(crop, looks: tried.looks), b > now.bold { slice = (tried, b) }
            }
        }

        // 3. Offer runners-up only when they are different and nearly as good.
        let sorted = finalists.sorted { $0.score > $1.score }
        let worthShowing = different(sorted, overlap: 0.35, limit: 3).enumerated()
            .filter { $0.offset == 0 || $0.element.score > max(sorted[0].score - 0.45, 0.4) }.map(\.element)
        // A bold slice goes first, with the wider views after it. Without one, the whole structure is always one of the choices.
        var offered = worthShowing
        if let slice { offered = [slice.shot] + worthShowing.filter { similarity($0.crop, slice.shot.crop) < 0.35 }.prefix(2) }
        if slicesWell, slice == nil, let whole = pool.filter({ $0.crop.width > area.width * 0.85 && taste.rejects($0.look) < 0.5 }).max(by: { $0.score < $1.score }) {
            if !worthShowing.contains(where: { similarity($0.crop, whole.crop) > 0.6 }) { offered = [worthShowing[0], whole] + worthShowing.dropFirst().prefix(1) }
        }
        return offered.enumerated().compactMap { rank, shot in
            let isBold = slice != nil && rank == 0, isExtra = rank > (slice == nil ? 0 : 1)
            let whole = found.filter { shot.crop.contains($0.rect) }
            let big = found.filter { isTooBig($0, in: area, aspect: aspect) }
            let closeUp = big.contains { cover(of: shot.crop, by: $0.rect) > 0.5 }
            let clipped = !closeUp && found.contains { isClipped($0.rect, by: shot.crop) }
            // An alternative that only shows part of something is not worth offering.
            if isExtra, whole.isEmpty, clipped { return nil }
            // Nor is a scrap of a bigger subject, like a giraffe's tail.
            let heaviest = whole.map(\.weight).max() ?? 0
            let isScrap = found.contains { s in
                guard s.weight >= heaviest, !isTooBig(s, in: area, aspect: aspect), !shot.crop.contains(s.rect) else { return false }
                return cover(of: shot.crop, by: s.rect) > 0.3 && cover(of: s.rect, by: shot.crop) < 0.35
            }
            if isExtra, isScrap { return nil }
            // Nor is one that slices through the thing people would look at.
            let slices = found.contains { s in
                guard s.weight >= heaviest, !isTooBig(s, in: area, aspect: aspect) else { return false }
                return isClipped(s.rect, by: shot.crop) && cover(of: shot.crop, by: s.rect) > 0.02
            }
            if isExtra, slices { return nil }
            var main = whole.max { $0.weight < $1.weight }
            if let m = main, !m.color.isEmpty {
                // Only mention a colour that is really the subject's, and big enough in the shot to notice.
                let isNoticeable = cover(of: shot.crop, by: m.rect) > 0.03
                main?.color = isNoticeable ? pixels.mainColor(in: scaled(m.rect, by: unit)) ?? "" : ""
            }
            let inside = main?.rect, color = main?.color ?? ""
            let faces = whole.filter { $0.weight >= faceWeight }.count
            let anchor = inside ?? shot.crop.insetBy(dx: shot.crop.width * 0.2, dy: shot.crop.height * 0.2)
            let picture = cut(shot.crop, from: image)
            let light = pixels.light(in: scaled(shot.crop, by: unit))
            let tiny = hasTinyFigure(shot.crop, in: found)
            // With a tiny figure in it, the picture is of the place.
            let sees = (tiny ? nil : title(whole)) ?? coloredLabel(main, in: image) ?? label(of: picture, people: !tiny)
            // An extra shot has to be of something.
            if isExtra, sees == "Best view" { return nil }
            let hasLines = lines.map { $0.strength > 0.4 && follows($0.point, in: scaled(shot.crop, by: unit)) } ?? false
            let face = whole.filter { $0.weight >= faceWeight }.map(\.rect).max { $0.width < $1.width }
            let isBacklit = face.map {
                let around = pixels.brightness(in: scaled(shot.crop, by: unit)), on = pixels.brightness(in: scaled($0.insetBy(dx: $0.width * 0.25, dy: $0.height * 0.25), by: unit))
                return on < 80 && around > on + 55
            } ?? false
            let small = scaled(shot.crop, by: unit), layout = pixels.layout(in: small)
            var also = isBold ? ["bold lines and color"] : []
            if isOddGroup(shot.crop, in: found, lone: loneRects) { also.append("odd number feels natural") }
            if let inside, layout.space * openness(around: inside, in: shot.crop) > 0.5 { also.append("clean open space") }
            if pixels.symmetry(in: small) > 0.6 { also.append("balanced and symmetrical") }
            if layout.pattern > 0.5 { also.append("repeating pattern") }
            if portrait(people, in: small, horizon: horizon)["gaze", default: 0] > 0.5 { also.append("room to look into") }
            if let inside, pixels.contrast(of: scaled(inside, by: unit)) > 0.7 { also.append("stands out clearly") }
            if layout.depth > 0.7 { also.append("layers add depth") }
            if layout.harmony > 0.8 { also.append("colors work together") }
            let cannotFit = !isBold && main == nil && big.contains { cover(of: shot.crop, by: $0.rect) > 0.4 }
            return Result(crop: scaled(shot.crop, by: unit), anchor: scaled(anchor, by: unit), score: shot.score,
                          sees: sees,
                          why: reasons(crop: shot.crop, subject: inside, faces: faces, clipped: clipped, closeUp: closeUp,
                                       light: light, color: color, tiny: tiny, lines: hasLines, also: also),
                          tip: faces == 0 && isCrowded(picture) ? "Wait for the crowd to thin out, then shoot." : color.isEmpty ? tip(for: Renderer.average(picture)) : "Let the \(color) stand out. Take the shot.",
                          move: move(sees: sees, main: tiny ? "" : main?.name ?? "", pitch: pitch, isBacklit: isBacklit, cannotFit: cannotFit,
                                     isFar: area.width / shot.crop.width > zoomRoom / 2.5, lines: hasLines, frame: light.frame), look: shot.look)
        }
    }

    /// What each measure is worth. Fitted to hand-marked framings of 81 public photos.
    static let weights: [String: Double] = [
        "framed": 0.81, "drawn": 0.55, "share": -0.23, "light": 1.1, "placed": 0.33, "horizon": 0.13, "symmetry": 0.12, "balance": 0.08,
        "lines": 0.2, "tiny": 0.21, "space": 0.19, "pattern": 0.12, "depth": 0.1, "odd": 0.09, "standsOut": 0.1, "harmony": 0.07, "mood": 0.25,
        "diagonal": 0.06, "sides": -0.08, "gaze": 0.15, "headroom": 0.12, "eyes": 0.1, "joints": -0.2, "throughHead": -0.1, "keepsBig": 0.31,
    ]

    /// How striking a slice of a building or bridge is: the structure to one side with a view past it, slanted lines, matching or
    /// opposite colours, and depth or a really good look. Nil when the whole view is better. From the user's own favourites.
    static func bold(_ layout: Pixels.Layout, light: Double, looks: Double) -> Double? {
        guard layout.diagonal > 0.3, layout.harmony > 0.5, looks > 0.3, layout.oneSided > 0.32, layout.space < 0.6, layout.depth > 0.7 || looks > 0.7 else { return nil }
        let lines: Double = 0.6 * layout.diagonal + 0.3 * layout.harmony
        let view: Double = 0.6 * layout.depth + 0.4 * min(layout.oneSided, 0.5)
        return 1.35 * looks + 1.1 * light + lines + view
    }

    /// What Vision sees in the whole scene, and how sure it is.
    private static func labels(of image: CIImage) -> [String: Float] {
        let request = VNClassifyImageRequest()
        try? VNImageRequestHandler(ciImage: Renderer.thumbnail(image, longSide: 1024)).perform([request])
        return Dictionary((request.results ?? []).map { ($0.identifier, $0.confidence) }) { a, _ in a }
    }

    /// The scene is of a building or bridge, not a far-off lighthouse, or a street with a car in front.
    static func isStructure(_ seen: [String: Float], with things: [String] = []) -> Bool {
        func has(_ names: [String]) -> Bool { names.contains { seen[$0, default: 0] > 0.4 } }
        let kinds = ["building", "bridge", "cityscape", "skyscraper", "arch", "dome", "smokestack", "roof", "domicile", "apartment", "castle", "tower", "house", "barn"]
        return (has(kinds) || things.contains(where: kinds.contains))
            && !has(["lighthouse", "people", "animal", "food", "vehicle"])
    }

    /// Land, water or woods, with nothing man-made or alive as the point of it.
    static func isNature(_ seen: [String: Float]) -> Bool {
        func has(_ names: [String]) -> Bool { names.contains { seen[$0, default: 0] > 0.4 } }
        return has(["land", "water_body", "mountain", "hill", "forest", "foliage", "waterfall", "rocks", "cliff", "canyon", "desert", "beach", "cave"])
            && !has(["structure", "people", "animal", "food", "vehicle", "sport"])
    }

    struct People {
        struct Face { var rect: CGRect; var facing: Double }   // facing -1 (left)...1 (right) in the picture
        var faces: [Face] = [], joints: [CGPoint] = []          // normalized, top-left
    }

    /// Which way people look, and where their knees, ankles, elbows and wrists are.
    private static func poses(in image: CIImage) -> People {
        let faces = VNDetectFaceLandmarksRequest(), bodies = VNDetectHumanBodyPoseRequest()
        let handler = VNImageRequestHandler(ciImage: image)
        for r in [faces, bodies] as [VNRequest] { try? handler.perform([r]) }
        var out = People()
        for f in faces.results ?? [] {
            // The nose moves towards the side they look to.
            var facing = 0.0
            if let nose = f.landmarks?.nose?.normalizedPoints, !nose.isEmpty {
                let x = nose.map { Double($0.x) }.reduce(0, +) / Double(nose.count)
                facing = min(max((x - 0.5) / 0.15, -1), 1)
            }
            out.faces.append(People.Face(rect: Geometry.flipped(f.boundingBox), facing: facing))
        }
        for body in bodies.results ?? [] {
            let names: [VNHumanBodyPoseObservation.JointName] = [.leftKnee, .rightKnee, .leftAnkle, .rightAnkle, .leftElbow, .rightElbow, .leftWrist, .rightWrist]
            for name in names {
                guard let p = try? body.recognizedPoint(name), p.confidence > 0.3 else { continue }
                out.joints.append(CGPoint(x: p.location.x, y: 1 - p.location.y))
            }
        }
        return out
    }

    /// The rules for people: room to look into, space above the head, eyes on the upper third, and no cuts at the joints.
    static func portrait(_ people: People, in crop: CGRect, horizon: CGFloat?) -> [String: Double] {
        var m: [String: Double] = [:]
        let cut = people.joints.filter { p in
            let nearBottom = abs(p.y - crop.maxY) < crop.height * 0.025 && p.x > crop.minX && p.x < crop.maxX
            let nearSide = min(abs(p.x - crop.minX), abs(p.x - crop.maxX)) < crop.width * 0.025 && p.y > crop.minY && p.y < crop.maxY
            return nearBottom || nearSide
        }
        m["joints"] = Double(min(cut.count, 2)) / 2
        let whole = people.faces.filter { crop.contains($0.rect) && $0.rect.height > crop.height * 0.06 }
        guard let face = whole.max(by: { $0.rect.height < $1.rect.height }) else { return m }
        let r = face.rect, tall = Double(r.height / crop.height), top = Double((r.minY - crop.minY) / crop.height)
        // The box starts at the eyebrows; hair adds about a third.
        let above = top - tall * 0.35
        m["headroom"] = nearness(abs(above - 0.09), full: 0.05, none: 0.17) - (above < 0 && tall < 0.5 ? 1 : 0)
        m["eyes"] = nearness(abs(top + tall * 0.3 - 0.36), full: 0.05, none: 0.18)
        if whole.count == 1 {
            let x = Double((r.midX - crop.minX) / crop.width), ahead = face.facing > 0 ? 1 - x : x
            m["gaze"] = abs(face.facing) * min(max((ahead - 0.5) / 0.15, -1), 1)
        }
        if let horizon, horizon > r.minY, horizon < r.maxY { m["throughHead"] = 1 }
        return m
    }

    /// 1 up to `full`, falling to 0 at `none`.
    private static func nearness(_ distance: Double, full: Double, none: Double) -> Double { min(max((none - distance) / (none - full), 0), 1) }

    /// 0...1: how well a subject sits: on the thirds or golden-ratio lines, best where two cross, or dead centre in a symmetrical picture.
    static func placement(of r: CGRect, in crop: CGRect, symmetry: Double) -> Double {
        let x = Double((r.midX - crop.minX) / crop.width), y = Double((r.midY - crop.minY) / crop.height)
        // The thirds (0.333) and golden ratio (0.382) lines are so close that one band covers both.
        func onLine(_ v: Double) -> Double { nearness(min(abs(v - 0.36), abs(v - 0.64)), full: 0.035, none: 0.12) }
        let across = onLine(x), down = onLine(y)
        let lined = max(0.7 * max(across, 0.7 * down), across * down)
        let centered = symmetry * nearness(abs(x - 0.5), full: 0.03, none: 0.1)
        // Something that fills the frame can't be off to one side, and needn't be.
        let fill = Double(max(r.width / crop.width, r.height / crop.height))
        return max(lined, centered, 0.6 * nearness(1 - fill, full: 0.25, none: 0.45))
    }

    /// 0...1: how much room there is around a subject.
    static func openness(around r: CGRect, in crop: CGRect) -> Double {
        nearness(Double(max(r.width / crop.width, r.height / crop.height)), full: 0.35, none: 0.6)
    }

    /// Three or five people, pets or lone things look more natural together than two or four.
    static func isOddGroup(_ crop: CGRect, in subjects: [Subject], lone: [CGRect]) -> Bool {
        let whole = subjects.filter { crop.contains($0.rect) }
        let living = headcount(whole) + whole.filter { !$0.name.isEmpty && $0.name != "person" }.count
        return [3, 5].contains(living > 0 ? living : lone.filter { crop.contains($0) }.count)
    }

    /// A face and its body are the same person, so count whichever there are more of.
    private static func headcount(_ whole: [Subject]) -> Int {
        let people = whole.filter { $0.name == "person" }
        let faces = people.filter { $0.weight >= faceWeight }.count
        return max(faces, people.count - faces)
    }

    /// A small person, whole and clear of the sides.
    static func hasTinyFigure(_ crop: CGRect, in subjects: [Subject]) -> Bool {
        let people = subjects.filter { $0.name == "person" && crop.contains($0.rect) }
        guard let tallest = people.map(\.rect).max(by: { $0.height < $1.height }), people.count < 4 else { return false }
        let x = (tallest.midX - crop.minX) / crop.width
        return tallest.height / crop.height > 0.025 && tallest.height / crop.height < 0.15 && x > 0.15 && x < 0.85
    }

    /// The lines run into the picture from below, to a spot well inside it.
    private static func follows(_ point: CGPoint, in crop: CGRect) -> Bool {
        let x = (point.x - crop.minX) / crop.width, y = (point.y - crop.minY) / crop.height
        return x > 0.25 && x < 0.75 && y > 0.2 && y < 0.65 && crop.width > 0.35
    }

    /// The one change of position that would help most, or nothing.
    static func move(sees: String, main: String, pitch: Double?, isBacklit: Bool, cannotFit: Bool, isFar: Bool, lines: Bool, frame: Double) -> String {
        if isBacklit { return "Swap sides so light hits their face" }
        if let pitch, pitch < -20 {
            if ["cat", "dog"].contains(main) { return "Crouch to its eye level" }
            if main == "person" { return "Get down to their eye level" }
        }
        if !main.isEmpty { return isFar ? "Walk closer for more detail" : "" }
        if cannotFit { return "Step back to fit it all in" }
        let last = sees.split(separator: " ").last.map { $0.lowercased() } ?? ""
        if ["airplane", "aircraft", "airliner", "helicopter", "bird", "kite", "moon", "balloon"].contains(last) { return "" }
        if isFar { return "Walk closer for more detail" }
        if ["water", "lake", "river", "puddle", "pond"].contains(last) { return "Crouch low to catch the reflection" }
        if lines, abs(pitch ?? 0) < 25 { return "Crouch low so the lines lead in" }
        if let pitch, pitch < 15, ["tower", "skyscraper", "statue", "monument", "obelisk"].contains(last) { return "Get low and shoot up to make it look grand" }
        if let pitch, pitch < -40, pitch > -80 { return "Hold the phone flat above it for a top-down shot" }
        if frame < 0.2, ["mountain", "lighthouse", "bridge", "skyscraper", "castle", "waterfall", "tower", "cityscape", "island", "monument"].contains(last) {
            return "Step back and frame it with a tree or arch"
        }
        return ""
    }

    static func isClipped(_ r: CGRect, by crop: CGRect) -> Bool {
        let i = crop.intersection(r)
        guard !i.isNull else { return false }
        let inside = i.width * i.height / (r.width * r.height)
        return inside > 0.05 && inside < 0.99
    }

    /// The two most telling things measured about the framing, in plain words.
    static func reasons(crop: CGRect, subject: CGRect?, faces: Int, clipped: Bool, closeUp: Bool = false,
                        light: Pixels.Light? = nil, color: String = "", tiny: Bool = false, lines: Bool = false, also: [String] = []) -> String {
        var out: [String] = []
        if faces > 1 { out.append("everyone's in frame") }
        if !color.isEmpty { out.append("the \(color) pops") }
        if tiny { out.append("tiny figure shows the scale") }
        if lines { out.append("lines lead you in") }
        out += also
        if let light {
            if light.frame > 0.6 { out.append("dark edges frame it") }
            if light.glow > 0.5 { out.append("warm glow") }
            if light.color > 0.6 { out.append("rich color") }
            if light.contrast > 0.75, light.blown < 0.06 { out.append("striking light") }
        }
        if let s = subject {
            let x = (s.midX - crop.minX) / crop.width
            let fill = max(s.width / crop.width, s.height / crop.height)
            if abs(x - 0.5) < 0.07 { out.append("centered") }
            else if min(abs(x - 1 / 3), abs(x - 2 / 3)) < 0.07 { out.append("on the thirds line") }
            if fill > 0.45 { out.append("fills the frame") } else if fill < 0.3 { out.append("room to breathe") }
        }
        if closeUp, subject == nil { out += ["fills the frame", "strong detail"] }
        if !clipped, !closeUp, subject != nil { out.append("nothing cut off") }
        if let light, light.messyEdge < 0.25 { out.append("clean edges") }
        if out.isEmpty { out.append("top photo score") }
        let text = out.prefix(2).joined(separator: " · ")
        return capitalized(text)
    }

    /// Advice from the shot's average colour, 0...255 per channel.
    static func tip(for color: [Int]) -> String {
        let (r, g, b) = (Double(color[0]), Double(color[1]), Double(color[2]))
        let light = 0.3 * r + 0.59 * g + 0.11 * b
        if light < 45 { return "Low light. Hold very still." }
        if light > 205 { return "Very bright. Tap the subject to balance it." }
        if r > b * 1.35 { return "Warm tones. Hold steady and shoot." }
        if b > r * 1.2 { return "Cool, clean tones. Hold steady and shoot." }
        return "Nice even light. Take the shot."
    }

    /// Several small figures in a picture that isn't about them.
    private static func isCrowded(_ picture: CIImage) -> Bool {
        let people = VNDetectHumanRectanglesRequest()
        people.upperBodyOnly = false
        try? VNImageRequestHandler(ciImage: Renderer.thumbnail(picture, longSide: 1200)).perform([people])
        let heights = (people.results ?? []).map(\.boundingBox.height)
        return heights.count >= 4 && heights.allSatisfy { $0 < 0.35 }
    }

    /// Names the people and pets that were actually detected: "Person & dog". Nil when there are none.
    static func title(_ whole: [Subject]) -> String? {
        let count = headcount(whole)
        var parts: [String] = []
        if count > 0 { parts.append(count == 1 ? "person" : "\(count) people") }
        for pet in ["dog", "cat"] {
            let n = whole.filter { $0.name == pet }.count
            if n > 0 { parts.append(n == 1 ? pet : "\(n) \(pet)s") }
        }
        return parts.isEmpty ? nil : capitalized(parts.joined(separator: " & "))
    }

    /// "Yellow car", when the main subject has a colour that stands out and is clearly something.
    private static func coloredLabel(_ subject: Subject?, in image: CIImage) -> String? {
        guard let subject, !subject.color.isEmpty else { return nil }
        let near = subject.rect.insetBy(dx: -subject.rect.width * 0.25, dy: -subject.rect.height * 0.25)
        let whole = CGRect(origin: .zero, size: image.extent.size)
        guard let thing = thing(in: cut(near.intersection(whole), from: image)) else { return nil }
        return capitalized("\(subject.color) \(thing)")
    }

    /// A quick look while nothing is being framed: how good the best of a few likely shots is.
    static func glance(at image: CIImage) -> Double {
        let eye = VNGenerateAttentionBasedSaliencyImageRequest()
        try? VNImageRequestHandler(ciImage: image).perform([eye])
        let pixels = Pixels(image), size = image.extent.size, area = CGRect(origin: .zero, size: size), aspect = size.width / size.height
        let spot = eye.results?.first?.salientObjects?.first.map { scaled(Geometry.flipped($0.boundingBox), by: size) }
        let center = spot.map { CGPoint(x: $0.midX, y: $0.midY) } ?? CGPoint(x: area.midX, y: area.midY)
        var crops = [area]
        for share in [0.7, 0.45] as [CGFloat] {
            crops.append(fitted(width: size.width * share, center: center, in: area, aspect: aspect, minWidth: 1))
        }
        let unit = CGSize(width: 1 / size.width, height: 1 / size.height)
        return crops.map { 1.2 * appeal(of: cut($0, from: image)) + pixels.light(in: scaled($0, by: unit)).score }.max() ?? 0
    }

    /// The most specific clear label that isn't a backdrop, or nil.
    private static func thing(in picture: CIImage) -> String? {
        let request = VNClassifyImageRequest()
        try? VNImageRequestHandler(ciImage: Renderer.thumbnail(picture, longSide: 512)).perform([request])
        let clear = (request.results ?? []).filter {
            $0.confidence > 0.5 && !vague.contains($0.identifier) && !backdrop.contains($0.identifier)
        }
        guard let top = clear.map(\.confidence).max() else { return nil }
        return clear.last(where: { $0.confidence > top - 0.005 }).map { plain($0.identifier) }
    }

    /// What Apple's classifier calls the picture, skipping words too vague to be useful.
    static func label(of image: CIImage, people countsPeople: Bool = true) -> String {
        let request = VNClassifyImageRequest(), people = VNDetectHumanRectanglesRequest()
        people.upperBodyOnly = false
        let handler = VNImageRequestHandler(ciImage: Renderer.thumbnail(image, longSide: 1024))
        for r in [request, people] as [VNRequest] { try? handler.perform([r]) }
        // People matter more than what they carry, and can be too small to spot until zoomed in.
        let seen = (people.results ?? []).filter { $0.boundingBox.height > 0.25 }.count
        if countsPeople, seen > 0 { return seen == 1 ? "Person" : "\(seen) people" }
        let results = request.results ?? []
        if countsPeople, results.contains(where: { $0.identifier == "people" && $0.confidence > 0.35 }) { return "People" }
        // "Sky" or "grass" only when there is nothing better to say.
        let clear = results.filter { $0.confidence > 0.35 && !vague.contains($0.identifier) }
        let things = clear.filter { !backdrop.contains($0.identifier) }
        let labels = things.isEmpty ? clear : things
        guard let top = labels.map(\.confidence).max() else { return "Best view" }
        // Ties run from general to specific (bird, eagle), so take the last.
        guard let best = labels.last(where: { $0.confidence > top - 0.005 }) else { return "Best view" }
        return capitalized(plain(best.identifier))
    }

    /// The classifier's word for it, as people would say it.
    private static func plain(_ id: String) -> String {
        ["automobile": "car", "waterways": "water", "lifesaver": "life ring"][id] ?? id.replacingOccurrences(of: "_", with: " ")
    }

    private static func capitalized(_ text: String) -> String { text.prefix(1).uppercased() + text.dropFirst() }

    private static let backdrop: Set<String> = ["building", "tower", "sky", "night_sky", "grass", "land", "water", "water_body", "ground", "road", "path", "floor", "wall"]
    private static let vague: Set<String> = [
        "animal", "mammal", "canine", "feline", "ungulates", "outdoor", "structure", "material", "people", "adult", "clothing",
        "plant", "land", "wood_processed", "wood_natural", "textile", "conveyance", "vehicle", "machine", "raptor", "liquid", "food",
        "consumer_electronics", "container", "furniture", "tool", "art", "interior_room", "blue_sky", "cloudy", "daytime", "document",
        "printed_page", "foliage", "sports_equipment", "recreation", "portal", "toy", "luggage", "bag",
    ]

    struct Scored { var crop: CGRect; var score: Double; var looks = 0.0; var look: [Float] = [] }

    /// Keeps the order, dropping anything too similar to an earlier entry.
    static func different(_ list: [Scored], overlap limit: CGFloat, limit count: Int) -> [Scored] {
        var kept: [Scored] = []
        for s in list where kept.count < count && !kept.contains(where: { similarity($0.crop, s.crop) > limit }) { kept.append(s) }
        return kept
    }

    /// Shared area over total area: 1 is identical, 0 is separate.
    static func similarity(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let i = a.intersection(b)
        guard !i.isNull else { return 0 }
        let shared = i.width * i.height
        return shared / (a.width * a.height + b.width * b.height - shared)
    }

    static func fitted(width: CGFloat, center: CGPoint, in area: CGRect, aspect: CGFloat, minWidth: CGFloat) -> CGRect {
        let widest = min(area.width, area.height * aspect)
        let w = min(max(width, minWidth), widest * wholeView), h = w / aspect
        return CGRect(x: min(max(center.x - w / 2, area.minX), area.maxX - w),
                      y: min(max(center.y - h / 2, area.minY), area.maxY - h), width: w, height: h)
    }

    /// Crops that put each subject at several sizes on the centre and thirds, then a general sweep.
    static func candidates(subjects: [CGRect], in area: CGRect, aspect: CGFloat, minWidth: CGFloat) -> [CGRect] {
        var out: [CGRect] = []
        let widest = min(area.width, area.height * aspect)
        func add(width: CGFloat, center: CGPoint) {
            let r = fitted(width: width, center: center, in: area, aspect: aspect, minWidth: minWidth)
            let isNew = !out.contains { abs($0.midX - r.midX) + abs($0.midY - r.midY) + abs($0.width - r.width) < r.width * 0.08 }
            if isNew { out.append(r) }
        }
        // Pairs, and everyone together, can be a better picture than any one of them.
        var groups: [CGRect] = []
        let mainOnes = subjects.prefix(6)   // heaviest first
        for i in mainOnes.indices { for j in mainOnes.indices where j > i { groups.append(mainOnes[i].union(mainOnes[j])) } }
        if subjects.count > 2 { groups.append(mainOnes.dropFirst().reduce(mainOnes[0]) { $0.union($1) }) }
        for s in subjects + groups {
            for fill in [0.55, 0.75, 0.35] as [CGFloat] {
                let w = max(s.width, s.height * aspect) / fill, h = w / aspect
                for (x, y) in [(0.5, 0.5), (1 / 3, 0.5), (2 / 3, 0.5), (0.5, 0.6), (1 / 3, 0.6), (2 / 3, 0.6), (0.36, 0.36), (0.64, 0.36)] as [(CGFloat, CGFloat)] {
                    add(width: w, center: CGPoint(x: s.midX + (0.5 - x) * w, y: s.midY + (0.5 - y) * h))
                }
            }
        }
        let scales: [CGFloat] = [wholeView, 0.85, 0.7, 0.55, 0.42, 0.3]
        let spots: [CGFloat] = [0.5, 0.35, 0.65, 0.2, 0.8]
        for scale in scales {
            for y in spots {
                for x in spots {
                    add(width: widest * scale, center: CGPoint(x: area.minX + area.width * x, y: area.minY + area.height * y))
                }
            }
        }
        // Far-off details that only a long zoom shows.
        for scale in [0.2, 0.13] as [CGFloat] {
            for y in stride(from: 0.1, through: 0.9, by: 0.1) as StrideThrough<CGFloat> {
                for x in stride(from: 0.1, through: 0.9, by: 0.1) as StrideThrough<CGFloat> {
                    add(width: widest * scale, center: CGPoint(x: area.minX + area.width * x, y: area.minY + area.height * y))
                }
            }
        }
        return out
    }

    /// No zoomed-in shot could hold all of it. Faces, people and pets always count as cut off instead.
    static func isTooBig(_ s: Subject, in area: CGRect, aspect: CGFloat) -> Bool {
        let widest = min(area.width, area.height * aspect), fill = max(s.rect.width / widest, s.rect.height / (widest / aspect))
        // Something nearly as big that runs off the edge is already cut, so it can't be shown whole either.
        let isCut = !area.insetBy(dx: area.width * 0.005, dy: area.height * 0.005).contains(s.rect)
        return s.name.isEmpty && (fill > 0.95 || (fill > 0.9 && isCut))
    }

    /// How much of the crop `r` fills, 0...1.
    static func cover(of crop: CGRect, by r: CGRect) -> Double {
        let i = crop.intersection(r)
        return i.isNull ? 0 : Double(i.width * i.height / (crop.width * crop.height))
    }

    /// A photo is about one thing: rewards the best whole, well-sized subject, with a little extra for company.
    /// Punishes cutting subjects off, framing that barely changes anything, and crops too small to look sharp.
    static func composition(_ crop: CGRect, subjects: [Subject], area: CGRect) -> Double {
        var whole: [Double] = [], cuts: [(cost: Double, weight: Double)] = [], cutFaces = 0.0, faces = 0.0
        var main = 0.0, mainWeight = 0.0
        for s in subjects {
            let overlap = crop.intersection(s.rect)
            if isTooBig(s, in: area, aspect: crop.width / crop.height) {
                // A building that can't fit is worth a close view: the more of the frame it fills, the better.
                // Shaving off just the tip looks like a mistake, though.
                let shaved = Double((crop.minY - s.rect.minY) / s.rect.height)
                let slip = shaved > 0.005 && shaved < 0.2 ? 0.5 : 1
                let value = s.weight * 0.8 * slip * min(cover(of: crop, by: s.rect) / 0.7, 1)
                whole.append(value)
                if value > main { main = value; mainWeight = s.weight }
                continue
            }
            let inside = overlap.isNull ? 0 : Double(overlap.width * overlap.height / (s.rect.width * s.rect.height))
            if inside > 0.99 {
                let fill = Double(max(s.rect.width / crop.width, s.rect.height / crop.height))
                let value = s.weight * (1 - min(abs(fill - 0.6) / 0.6, 1))
                whole.append(value)
                if value > main { main = value; mainWeight = s.weight }
                if s.weight >= faceWeight { faces += 1 }
            } else {
                // Slicing through something tiny in the background hardly shows.
                let size = min(1, Double(max(s.rect.width / crop.width, s.rect.height / crop.height)) / 0.15)
                let cost = s.weight * size * size * min(1, inside * 2, (1 - inside) * 4)
                if !s.name.isEmpty { cutFaces += cost } else { cuts.append((cost, s.weight)) }
            }
        }
        let company = whole.reduce(0, +) - main
        // With a whole subject in the shot, a clipped neighbour is only background, unless it matters more.
        var cutCost = 0.0
        for c in cuts { cutCost += c.cost * (main > 0.08 && c.weight <= mainWeight ? 0.45 : 1.5) }
        let share = Double(crop.width / min(area.width, area.height * crop.width / crop.height))
        var score = 1.5 * main + 0.15 * company
        score += 0.12 * min(max(faces - 1, 0), 3)
        score -= cutCost + 2.5 * cutFaces
        score -= 0.2 * max(0, share - 0.55)
        score -= 0.12 * max(0, log2(Double(area.width / crop.width) / 8))
        return score
    }

    /// -1...1 from Vision's aesthetics model, or 0 where the model can't run.
    static func appeal(of image: CIImage) -> Double {
        let small = Renderer.thumbnail(image, longSide: 384)
        let request = VNCalculateImageAestheticsScoresRequest()
        try? VNImageRequestHandler(ciImage: small).perform([request])
        return Double(request.results?.first?.overallScore ?? 0)
    }

    /// Looks again at nine overlapping parts of the view, to find what's too small or far away to notice in the whole.
    private static func closeUps(of image: CIImage, havePeople: Bool) -> [Subject] {
        var out: [Subject] = []
        for y in [0, 0.25, 0.5] as [CGFloat] {
            for x in [0, 0.25, 0.5] as [CGFloat] {
                let tile = CGRect(x: x, y: y, width: 0.5, height: 0.5)
                let part = Renderer.thumbnail(cut(scaled(tile, by: image.extent.size), from: image), longSide: 1200)
                let objects = VNGenerateObjectnessBasedSaliencyImageRequest(), animals = VNRecognizeAnimalsRequest()
                let people = VNDetectHumanRectanglesRequest()
                people.upperBodyOnly = false
                let handler = VNImageRequestHandler(ciImage: part)
                for r in [objects, animals, people] as [VNRequest] { try? handler.perform([r]) }
                func add(_ boxes: [CGRect], weight: Double, name: String = "", smallest: CGFloat = 0.04) {
                    for box in boxes {
                        let r = Geometry.flipped(box)
                        // Skip what fills the tile, and what its inner edges cut through.
                        let isCut = (x > 0 && r.minX < 0.02) || (x < 0.5 && r.maxX > 0.98) || (y > 0 && r.minY < 0.02) || (y < 0.5 && r.maxY > 0.98)
                        guard !isCut, r.width * r.height < 0.4, r.width > smallest / 3, r.height > smallest, smallest < 0.04 || r.width > smallest else { continue }
                        out.append(Subject(rect: CGRect(x: x + r.minX / 2, y: y + r.minY / 2, width: r.width / 2, height: r.height / 2),
                                           weight: weight, name: name))
                    }
                }
                add(objects.results?.first?.salientObjects?.map(\.boundingBox) ?? [], weight: 0.22)
                for a in animals.results ?? [] {
                    add([a.boundingBox], weight: 0.3, name: pet(at: a.boundingBox, in: part) ?? a.labels.first?.identifier.lowercased() ?? "")
                }
                // Distant passers-by only matter when there's nobody nearer.
                if !havePeople { add((people.results ?? []).map(\.boundingBox).sorted { $0.height > $1.height }.prefix(2).map { $0 }, weight: 0.2, name: "person", smallest: 0.03) }
            }
        }
        return out
    }

    private static func names(of subjects: [Subject], in image: CIImage, size: CGSize) -> [Spotted] {
        var out: [Spotted] = []
        for s in subjects where out.count < 5 {
            let near = s.rect.insetBy(dx: -s.rect.width * 0.1, dy: -s.rect.height * 0.1).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            guard let name = s.name.isEmpty ? thing(in: cut(scaled(near, by: size), from: image)) : s.name else { continue }
            out.append(Spotted(rect: s.rect, name: capitalized(name)))
        }
        return out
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

        func top(_ rects: [CGRect]?, _ count: Int, _ weight: Double, _ name: String = "") -> [Subject] {
            let area = { (r: CGRect) -> CGFloat in r.width * r.height }
            let usable: [CGRect] = (rects ?? []).map { Geometry.flipped($0) }.filter { area($0) < 0.85 && $0.width > 0.01 }
            let largest: [CGRect] = usable.sorted { area($0) > area($1) }
            return largest.prefix(count).map { Subject(rect: $0, weight: weight, name: name) }
        }
        /// Everyone about as close as the nearest person, not passers-by far behind.
        func prominent(_ rects: [CGRect]) -> [CGRect] {
            let sorted = rects.map { Geometry.flipped($0) }.sorted { $0.height > $1.height }
            return Array(sorted.filter { $0.height > sorted[0].height * 0.45 }.prefix(6))
        }
        let heads = prominent(faces.results?.map(\.boundingBox) ?? []).map {
            Subject(rect: $0.insetBy(dx: -$0.width * 0.4, dy: -$0.height * 0.4), weight: faceWeight, name: "person")
        }
        var all: [Subject] = []
        for box in (animals.results ?? []).prefix(4) {
            all += top([box.boundingBox], 1, 0.4, pet(at: box.boundingBox, in: image) ?? box.labels.first?.identifier.lowercased() ?? "")
        }
        all += heads
        all += top(cutouts.results?.first.map { boxes(in: $0.instanceMask) }, 3, 0.35)
        all += top(people.results?.map(\.boundingBox), 2, 0.3, "person")
        all += top(salient.results?.first?.salientObjects?.map(\.boundingBox), 2, 0.2)
        // The attention map already counts in the ranking, so its box is only a fallback.
        if all.isEmpty { all += top(eye.results?.first?.salientObjects?.map(\.boundingBox), 1, 0.15) }
        return (distinct(all), Attention(eye.results?.first?.pixelBuffer))
    }

    /// The pet detector mixes up cats and dogs, so ask the general classifier which one this is.
    private static func pet(at box: CGRect, in image: CIImage) -> String? {
        let e = image.extent
        let r = CGRect(x: e.minX + box.minX * e.width, y: e.minY + box.minY * e.height, width: box.width * e.width, height: box.height * e.height)
        let near = r.insetBy(dx: -r.width * 0.15, dy: -r.height * 0.15).intersection(e)
        let picture = image.cropped(to: near).transformed(by: CGAffineTransform(translationX: -near.minX, y: -near.minY))
        let request = VNClassifyImageRequest()
        try? VNImageRequestHandler(ciImage: Renderer.thumbnail(picture, longSide: 512)).perform([request])
        func sure(_ names: Set<String>) -> Float {
            (request.results ?? []).filter { names.contains($0.identifier) }.map(\.confidence).max() ?? 0
        }
        let cat = sure(["cat", "feline", "adult_cat", "kitten"]), dog = sure(["dog", "canine"])
        guard max(cat, dog) > 0.15 else { return nil }
        return cat > dog ? "cat" : "dog"
    }

    /// Several detectors often report the same thing: keep it once, at its highest weight, with whichever name is known.
    static func distinct(_ all: [Subject]) -> [Subject] {
        var kept: [Subject] = []
        for s in all.sorted(by: { $0.weight > $1.weight }) {
            guard let i = kept.firstIndex(where: { similarity($0.rect, s.rect) > 0.45 }) else { kept.append(s); continue }
            if kept[i].name.isEmpty { kept[i].name = s.name }
            if kept[i].color.isEmpty { kept[i].color = s.color }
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
    /// Apple's auto-enhance, light finishing, and whichever gentle colour grade scores highest. The original is saved untouched.
    static func best(for image: CIImage, style: Look) -> Edits {
        var base = Edits()
        base.auto = 1
        base.sharpness = 0.25
        base.vignette = 0.12
        if style != .original { base.look = style; return base }

        let small = Renderer.thumbnail(image, longSide: 512), whole = CGRect(x: 0, y: 0, width: 1, height: 1)
        let before = Pixels(small).light(in: whole)
        var best = (edits: base, score: -Double.infinity)
        for auto in [1, 0.5] {
            // No .dusk: it turns greys and skies purple, and the score below likes that far too much.
            for look in [Look.cine, .honey, .sienna, .arctic, .moss] {
                var e = base
                e.auto = auto; e.look = look; e.strength = 0.45
                let graded = Renderer.render(small, e), after = Pixels(graded).light(in: whole)
                // Black shadows, white skies and faded colours can't be won back.
                let lost = max(0, after.crushed - before.crushed) + max(0, after.blown - before.blown)
                let score = BestShot.appeal(of: graded) - 2 * lost - 0.4 * max(0, before.color - after.color)
                if score > best.score { best = (e, score) }
            }
        }
        return best.edits
    }
}
