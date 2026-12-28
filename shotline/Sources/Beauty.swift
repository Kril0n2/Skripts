import CoreImage

/// A small copy of the scene, for measuring light and colour in hundreds of crops quickly.
struct Pixels {
    let width: Int, height: Int
    private let rgba: [UInt8]
    private var isDark = 1.0   // 0...1: orange paint in daylight is not a glowing light

    init(_ image: CIImage, longSide: CGFloat = 200) {
        let small = Renderer.thumbnail(image, longSide: longSide)
        width = max(Int(small.extent.width), 1); height = max(Int(small.extent.height), 1)
        var px = [UInt8](repeating: 0, count: width * height * 4)
        Renderer.context.render(small, toBitmap: &px, rowBytes: width * 4, bounds: CGRect(x: 0, y: 0, width: width, height: height),
                                format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        rgba = px
        isDark = min(max((110 - brightness(in: CGRect(x: 0, y: 0, width: 1, height: 1))) / 40, 0), 1)
    }

    struct Light {
        var mood = 0.0          // 0...1: deep shadows, strong contrast and quiet colour
        var blown = 0.0, crushed = 0.0     // share of pixels with no detail left
        var contrast = 0.0, color = 0.0    // 0...1
        var messyEdge = 0.0                // 0...1: things sliced through by the top or bottom edge
        var frame = 0.0                    // 0...1: dark sides around a brighter middle, like an arch, trees or an alley
        var glow = 0.0                     // 0...1: warm lights in a dark scene

        /// About -0.6...0.85: how good the light, colour and borders are.
        var score: Double {
            // Deep shadow is wasted space, unless it surrounds something bright. Then it's what makes the picture.
            let moody = max(frame, glow)
            let lost = 0.8 * max(0, blown - 0.03) + 0.4 * max(0, crushed - 0.08) * (1 - moody)
            return 0.15 * contrast + 0.3 * color + 0.25 * frame + 0.15 * glow
                - min(lost, 0.35) - 0.3 * messyEdge * (1 - 0.6 * frame)
        }
    }

    /// Measures a normalized, top-left rect.
    /// Fitted to the 28 nature photos the user marked out of 155. Mostly black is not a mood.
    static func mood(dark: Double, contrast: Double, chroma: Double) -> Double {
        func ramp(_ v: Double, _ low: Double, _ high: Double) -> Double { min(max((v - low) / (high - low), 0), 1) }
        guard dark < 0.6 else { return 0 }
        let shadows = ramp(dark, 0.03, 0.3), punch = ramp(contrast, 0.12, 0.26), quiet = 1 - ramp(chroma, 0.08, 0.28)
        return (shadows + punch + quiet) / 3
    }

    func light(in r: CGRect) -> Light {
        let x0 = min(max(Int(r.minX * CGFloat(width)), 0), width - 1), x1 = min(max(Int(r.maxX * CGFloat(width)), x0 + 1), width)
        let y0 = min(max(Int(r.minY * CGFloat(height)), 0), height - 1), y1 = min(max(Int(r.maxY * CGFloat(height)), y0 + 1), height)
        var luma = Spread(), redGreen = Spread(), yellowBlue = Spread(), top = Spread(), bottom = Spread()
        var blown = 0.0, crushed = 0.0, dark = 0.0, chroma = 0.0
        var left = Spread(), right = Spread(), middle = Spread(), warm = Spread(), rest = Spread()
        let w = x1 - x0, h = y1 - y0, side = max(w * 14 / 100, 1)
        let core = (x: (x0 + w * 3 / 10)...(x0 + w * 7 / 10), y: (y0 + h / 5)...(y0 + h * 3 / 4))
        for y in y0..<y1 {
            for x in x0..<x1 {
                let i = (y * width + x) * 4
                let r = Double(rgba[i]), g = Double(rgba[i + 1]), b = Double(rgba[i + 2])
                let l = 0.3 * r + 0.59 * g + 0.11 * b
                luma.add(l)
                redGreen.add(r - g)
                yellowBlue.add((r + g) / 2 - b)
                if l > 250 { blown += 1 }
                if l < 10 { crushed += 1 }
                if l < 51 { dark += 1 }
                chroma += max(r, g, b) - min(r, g, b)
                if x < x0 + side { left.add(l) }
                if x >= x1 - side { right.add(l) }
                if core.x.contains(x), core.y.contains(y) { middle.add(l) }
                if r > 200, r > b * 1.5, l > 120 { warm.add(l) } else { rest.add(l) }
                if y == y0 { top.add(l) }
                if y == y1 - 1 { bottom.add(l) }
            }
        }
        // Hasler and Süsstrunk's measure of how colourful a photo looks.
        let vivid = hypot(redGreen.deviation, yellowBlue.deviation) + 0.3 * hypot(redGreen.mean, yellowBlue.mean)
        var out = Light()
        out.blown = blown / luma.count
        out.crushed = crushed / luma.count
        out.contrast = min(luma.deviation / 65, 1)
        out.color = min(vivid / 75, 1)
        out.mood = Pixels.mood(dark: dark / luma.count, contrast: luma.deviation / 255, chroma: chroma / luma.count / 255)
        out.messyEdge = 0.7 * min(top.deviation / 60, 1) + 0.3 * min(bottom.deviation / 60, 1)
        func ramp(_ v: Double, from low: Double, to high: Double) -> Double { min(max((v - low) / (high - low), 0), 1) }
        /// How much darker than the middle one side is.
        func framing(_ side: Double) -> Double {
            max(ramp(middle.mean - side, from: 15, to: 60), ramp(middle.mean / (side + 8), from: 1.4, to: 2.2) * ramp(middle.mean, from: 0, to: 45))
                * ramp(-side, from: -110, to: -60)
        }
        if w > 12, h > 12 {
            // Both sides is a real frame; one side alone still helps a little.
            let l = framing(left.mean), r = framing(right.mean)
            out.frame = max(min(l, r), 0.35 * max(l, r))
            let lit = warm.count / luma.count
            if rest.count > 0 { out.glow = isDark * ramp(lit, from: 0, to: 0.01) * ramp(-lit, from: -0.3, to: -0.15) * ramp(-rest.mean, from: -75, to: -45) }
        }
        return out
    }

    /// Where strong slanted lines in the lower half run to, like rails, a road or a bridge, and how strongly (0...1).
    func leadingLines() -> (point: CGPoint, strength: Double)? {
        struct Edge { var x, y, nx, ny, power: Double }
        var edges: [Edge] = [], total = 0.0
        func l(_ x: Int, _ y: Int) -> Double {
            let i = (y * width + x) * 4
            return 0.3 * Double(rgba[i]) + 0.59 * Double(rgba[i + 1]) + 0.11 * Double(rgba[i + 2])
        }
        guard width > 20, height > 20 else { return nil }
        for y in (height * 45 / 100)..<(height - 1) {
            for x in 1..<(width - 1) {
                let gx = (l(x + 1, y) - l(x - 1, y)) / 2, gy = (l(x, y + 1) - l(x, y - 1)) / 2, size = hypot(gx, gy)
                guard size > 12, min(abs(gx), abs(gy)) / size > 0.3 else { continue }
                edges.append(Edge(x: Double(x), y: Double(y), nx: gx / size, ny: gy / size, power: min(size, 60)))
                total += min(size, 60)
            }
        }
        guard edges.count > 60 else { return nil }
        let w = Double(width), h = Double(height)
        var best = (point: CGPoint.zero, share: 0.0)
        for v in stride(from: 0.25, through: 0.6, by: 0.05) {
            for u in stride(from: 0.25, through: 0.75, by: 0.0625) {
                var hits = 0.0
                for e in edges {
                    let dx = e.x - u * w, dy = e.y - v * h
                    if abs(dx * e.nx + dy * e.ny) < 0.05 * w, dx * dx + dy * dy > 0.04 * w * w { hits += e.power }
                }
                if hits / total > best.share { best = (CGPoint(x: u, y: v), hits / total) }
            }
        }
        // By chance about a tenth to a fifth of the edges line up on some point.
        let strength = min(max((best.share - 0.22) / 0.12, 0), 1)
        return strength > 0 ? (best.point, strength) : nil
    }

    /// 0...1: how alike the left and right halves of a normalized, top-left rect are.
    func symmetry(in r: CGRect) -> Double {
        var within = Spread(), apart = 0.0
        for v in 0..<16 {
            let y = min(max(Int((r.minY + r.height * (CGFloat(v) + 0.5) / 16) * CGFloat(height)), 0), height - 1)
            var line: [Double] = []
            for u in 0..<16 { line.append(luma(min(max(Int((r.minX + r.width * (CGFloat(u) + 0.5) / 16) * CGFloat(width)), 0), width - 1), y)) }
            // Sky over ground is alike on both sides without being symmetrical, so compare within each row.
            let mean = line.reduce(0, +) / 16
            for u in 0..<16 { within.add(line[u] - mean) }
            for u in 0..<8 { apart += abs(line[u] - line[15 - u]) }
        }
        // Nor is an empty wall.
        guard within.deviation > 12 else { return 0 }
        // Unrelated halves differ by about 1.1 deviations.
        return min(max((0.85 - apart / 128 / within.deviation) / 0.45, 0), 1)
    }

    struct Layout {
        var space = 0.0     // 0...1: how much of it is plain, like clear sky or a blank wall
        var pattern = 0.0   // 0...1: something repeats across it, like windows or columns
        var depth = 0.0     // 0...1: a detailed foreground, then a middle, then a background, each unlike the next
        var harmony = 0.0   // 0...1: the colours are neighbours, or opposites like orange and blue
        var balance = 0.0   // 0...1: about as much going on at the left as at the right
        var oneSided = 0.0  // 0...1: more going on at one side than the other
        var diagonal = 0.0  // 0...1: slanted edges, which feel livelier than level ones
        var messySides = 0.0 // 0...1: things sliced through by the left or right edge
    }

    /// Measures a normalized, top-left rect.
    func layout(in r: CGRect) -> Layout {
        var out = Layout()
        let across = 48, down = 32
        guard r.width * CGFloat(width) >= 16, r.height * CGFloat(height) >= 16 else { return out }
        var grid = [Double](repeating: 0, count: across * down)
        var bands = [SIMD3<Double>](repeating: .zero, count: 3), foreground = Spread()
        var hues = [Double](repeating: 0, count: 12)
        for v in 0..<down {
            let y = min(max(Int((r.minY + r.height * (CGFloat(v) + 0.5) / CGFloat(down)) * CGFloat(height)), 0), height - 1)
            for u in 0..<across {
                let x = min(max(Int((r.minX + r.width * (CGFloat(u) + 0.5) / CGFloat(across)) * CGFloat(width)), 0), width - 1)
                grid[v * across + u] = luma(x, y)
                let i = (y * width + x) * 4
                // Rows 0-9 are the background, 11-20 the middle, 22-31 the foreground.
                if v % 11 != 10 { bands[v / 11] += SIMD3(Double(rgba[i]), Double(rgba[i + 1]), Double(rgba[i + 2])) / Double(10 * across) }
                if v > 21 { foreground.add(luma(x, y)) }
                let c = SIMD3(Double(rgba[i]), Double(rgba[i + 1]), Double(rgba[i + 2])), range = c.max() - c.min()
                if range > 25 {
                    let turn = c.x == c.max() ? (c.y - c.z) / range : c.y == c.max() ? 2 + (c.z - c.x) / range : 4 + (c.x - c.y) / range
                    hues[(Int((turn * 2).rounded()) + 12) % 12] += range
                }
            }
        }
        func ramp(_ v: Double, from low: Double, to high: Double) -> Double { min(max((v - low) / (high - low), 0), 1) }

        var plain = 0.0
        for v in 0..<8 {
            for u in 0..<12 {
                var cell = Spread()
                for b in 0..<4 { for a in 0..<4 { cell.add(grid[(v * 4 + b) * across + u * 4 + a]) } }
                if cell.deviation < 9 { plain += 1 }
            }
        }
        out.space = ramp(plain / 96, from: 0.45, to: 0.7)

        let colour = hues.reduce(0, +)
        if colour > 12 * Double(across * down) {
            func three(_ i: Int) -> Double { hues[(i + 11) % 12] + hues[i % 12] + hues[(i + 1) % 12] }
            let best = (0..<12).map { i -> Double in three(i) + (three(i + 6) > 0.1 * colour ? three(i + 6) : 0) }.max() ?? 0
            out.harmony = ramp(best / colour, from: 0.8, to: 1)
        }

        var edges = 0.0, slanted = 0.0, left = 0.0, right = 0.0
        let stepX = Double(r.width) * Double(width) / Double(across), stepY = Double(r.height) * Double(height) / Double(down)
        for v in 1..<(down - 1) {
            for u in 1..<(across - 1) {
                let gx = (grid[v * across + u + 1] - grid[v * across + u - 1]) / stepX
                let gy = (grid[(v + 1) * across + u] - grid[(v - 1) * across + u]) / stepY
                let size = hypot(gx, gy)
                if u < across / 2 { left += size } else { right += size }
                guard size * stepX > 20 else { continue }
                edges += size
                if min(abs(gx), abs(gy)) / size > 0.42 { slanted += size }
            }
        }
        if edges > 0 { out.diagonal = ramp(slanted / edges, from: 0.2, to: 0.45) }
        if max(left, right) > 0 {
            out.oneSided = 1 - min(left, right) / max(left, right)
            out.balance = ramp(1 - out.oneSided, from: 0.3, to: 0.75)
        }
        var first = Spread(), last = Spread()
        for v in 0..<down { first.add(grid[v * across]); last.add(grid[v * across + across - 1]) }
        out.messySides = 0.5 * min(first.deviation / 60, 1) + 0.5 * min(last.deviation / 60, 1)

        // How alike the picture is to itself moved sideways. A pattern matches again after not matching.
        var varies = 0.0
        for v in 0..<down {
            let row = v * across
            let mean = grid[row..<(row + across)].reduce(0, +) / Double(across)
            for u in 0..<across { grid[row + u] -= mean; varies += grid[row + u] * grid[row + u] }
        }
        varies /= Double(across * down)
        if varies > 150 {
            var lowest = 1.0
            for shift in 1...16 {
                var match = 0.0
                for v in 0..<down { for u in 0..<(across - shift) { match += grid[v * across + u] * grid[v * across + u + shift] } }
                match /= Double(down * (across - shift)) * varies
                lowest = min(lowest, match)
                if shift > 2 { out.pattern = max(out.pattern, ramp(match - max(lowest, -0.3), from: 0.1, to: 0.35) * ramp(match, from: 0.05, to: 0.2)) }
            }
        }

        func apart(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> Double { let d = a - b; return (d * d).sum().squareRoot() }
        out.depth = ramp(min(apart(bands[0], bands[1]), apart(bands[1], bands[2])), from: 25, to: 60) * ramp(foreground.deviation, from: 8, to: 20)
        return out
    }

    /// 0...1: how much a normalized, top-left rect differs in colour from what's around it.
    func contrast(of r: CGRect) -> Double {
        let around = r.insetBy(dx: -r.width * 0.35, dy: -r.height * 0.35), core = r.insetBy(dx: r.width * 0.15, dy: r.height * 0.15)
        var inside = SIMD3<Double>.zero, outside = SIMD3<Double>.zero, a = 0.0, b = 0.0
        for v in 0..<24 {
            for u in 0..<24 {
                let p = CGPoint(x: around.minX + around.width * (CGFloat(u) + 0.5) / 24, y: around.minY + around.height * (CGFloat(v) + 0.5) / 24)
                guard p.x >= 0, p.x < 1, p.y >= 0, p.y < 1 else { continue }
                let i = (Int(p.y * CGFloat(height)) * width + Int(p.x * CGFloat(width))) * 4
                let c = SIMD3(Double(rgba[i]), Double(rgba[i + 1]), Double(rgba[i + 2]))
                if core.contains(p) { inside += c; a += 1 } else if !r.contains(p) { outside += c; b += 1 }
            }
        }
        guard a > 0, b > 0 else { return 0 }
        let d = inside / a - outside / b
        return min(max(((d * d).sum().squareRoot() - 20) / 70, 0), 1)
    }

    /// How far down the picture a level skyline or shore runs, 0...1, when there is a clear one.
    func horizon() -> CGFloat? {
        let band = max(height / 25, 2)
        guard width > 20, height > 6 * band else { return nil }
        let columns = 12
        var best = (y: 0, step: 0.0)
        for y in (2 * band)..<(height - 2 * band) {
            var steps: [Double] = []
            for c in 0..<columns {
                let x = (2 * c + 1) * width / (2 * columns)
                var above = 0.0, below = 0.0
                for d in 1...band { above += luma(x, y - d); below += luma(x, y + d) }
                steps.append((above - below) / Double(band))
            }
            // Nearly every column has to change the same way.
            steps.sort()
            let step = max(steps[2], -steps[columns - 3])
            if step > best.step { best = (y, step) }
        }
        return best.step > 18 ? CGFloat(best.y) / CGFloat(height) : nil
    }

    private func luma(_ x: Int, _ y: Int) -> Double {
        let i = (y * width + x) * 4
        return 0.3 * Double(rgba[i]) + 0.59 * Double(rgba[i + 1]) + 0.11 * Double(rgba[i + 2])
    }

    /// Average brightness of a normalized, top-left rect, 0...255.
    func brightness(in r: CGRect) -> Double {
        var all = Spread()
        for y in max(Int(r.minY * CGFloat(height)), 0)..<max(min(Int(r.maxY * CGFloat(height)), height), max(Int(r.minY * CGFloat(height)), 0)) {
            for x in max(Int(r.minX * CGFloat(width)), 0)..<max(min(Int(r.maxX * CGFloat(width)), width), max(Int(r.minX * CGFloat(width)), 0)) {
                let i = (y * width + x) * 4
                all.add(0.3 * Double(rgba[i]) + 0.59 * Double(rgba[i + 1]) + 0.11 * Double(rgba[i + 2]))
            }
        }
        return all.count > 0 ? all.mean : 128
    }

    struct Pop { var color: String, rect: CGRect }   // normalized, top-left

    /// Splashes of strong colour that are rare in the scene: a yellow car, an orange lifebuoy. Biggest first.
    func pops() -> [Pop] {
        var names = [String](repeating: "", count: width * height)
        var totals: [String: Int] = [:]
        for i in names.indices {
            guard let name = strongColor(rgba[i * 4], rgba[i * 4 + 1], rgba[i * 4 + 2]) else { continue }
            names[i] = name
            totals[name, default: 0] += 1
        }
        let all = Double(width * height)
        var found: [(pop: Pop, size: Int)] = []
        for start in names.indices where !names[start].isEmpty {
            let name = names[start]
            var x0 = width, x1 = 0, y0 = height, y1 = 0, size = 0
            var queue = [start]
            names[start] = ""
            while let i = queue.popLast() {
                let x = i % width, y = i / width
                size += 1
                x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
                // Reach over one-pixel gaps such as trim and highlights.
                for ny in max(y - 2, 0)...min(y + 2, height - 1) {
                    for nx in max(x - 2, 0)...min(x + 2, width - 1) where names[ny * width + nx] == name {
                        names[ny * width + nx] = ""
                        queue.append(ny * width + nx)
                    }
                }
            }
            // A colour that is everywhere doesn't stand out, and a speck isn't a subject.
            guard Double(size) / all > 0.002, Double(totals[name] ?? 0) / all < 0.12 else { continue }
            let rect = CGRect(x: CGFloat(x0) / CGFloat(width), y: CGFloat(y0) / CGFloat(height),
                              width: CGFloat(x1 - x0 + 1) / CGFloat(width), height: CGFloat(y1 - y0 + 1) / CGFloat(height))
            found.append((Pop(color: name, rect: rect), size))
        }
        return found.sorted { $0.size > $1.size }.prefix(3).map(\.pop)
    }

    /// Small sharp things on plain surroundings, like a plane in the sky or a boat at sea. Normalized, top-left, clearest first.
    /// Also finds glints and wisps of cloud, so check what they are.
    func loners() -> [CGRect] {
        let w = width, h = height, long = max(w, h), reach = long / 16
        let row = w + 1
        var light = [Double](repeating: 0, count: w * h)
        for i in light.indices {
            let r = Double(rgba[i * 4]), g = Double(rgba[i * 4 + 1]), b = Double(rgba[i * 4 + 2])
            light[i] = 0.3 * r + 0.59 * g + 0.11 * b
        }
        // Running totals, to average any block at once.
        var total = [Double](repeating: 0, count: row * (h + 1))
        for y in 0..<h {
            var line = 0.0
            for x in 0..<w {
                line += light[y * w + x]
                total[(y + 1) * row + x + 1] = total[y * row + x + 1] + line
            }
        }
        var differs = [Bool](repeating: false, count: w * h)
        for y in 0..<h {
            let above = max(y - reach, 0), below = min(y + reach + 1, h)
            for x in 0..<w {
                let left = max(x - reach, 0), right = min(x + reach + 1, w)
                let lower = total[below * row + right] - total[below * row + left]
                let upper = total[above * row + right] - total[above * row + left]
                let average = (lower - upper) / Double((right - left) * (below - above))
                differs[y * w + x] = abs(light[y * w + x] - average) > 28
            }
        }
        var found: [(rect: CGRect, clarity: Double)] = []
        for start in differs.indices where differs[start] {
            var queue = [start], spots: [Int] = [], x0 = w, x1 = 0, y0 = h, y1 = 0
            differs[start] = false
            while let i = queue.popLast() {
                let x = i % w, y = i / w
                spots.append(i)
                x0 = min(x0, x); x1 = max(x1, x + 1); y0 = min(y0, y); y1 = max(y1, y + 1)
                for ny in max(y - 2, 0)...min(y + 2, h - 1) {
                    for nx in max(x - 2, 0)...min(x + 2, w - 1) where differs[ny * w + nx] {
                        differs[ny * w + nx] = false
                        queue.append(ny * w + nx)
                    }
                }
            }
            let size = max(x1 - x0, y1 - y0)
            guard spots.count >= 6, size <= long / 10, x0 > 1, y0 > 1, x1 < w - 1, y1 < h - 1 else { continue }
            let gap = max(size * 7 / 10, long / 50)
            var around = Spread()
            for y in max(y0 - gap, 0)..<min(y1 + gap, h) {
                let isBeside = y >= y0 - 2 && y < y1 + 2
                for x in max(x0 - gap, 0)..<min(x1 + gap, w) {
                    if isBeside, x >= x0 - 2, x < x1 + 2 { continue }
                    around.add(light[y * w + x])
                }
            }
            guard around.count > 0 else { continue }
            let strongest = spots.map { abs(light[$0] - around.mean) }.sorted().suffix(max(spots.count / 4, 3))
            let contrast = strongest.reduce(0, +) / Double(strongest.count), clarity = contrast / max(around.deviation, 5)
            guard contrast > 45, clarity > 6 else { continue }
            let rect = CGRect(x: CGFloat(x0) / CGFloat(w), y: CGFloat(y0) / CGFloat(h),
                              width: CGFloat(x1 - x0) / CGFloat(w), height: CGFloat(y1 - y0) / CGFloat(h))
            found.append((rect, clarity))
        }
        return found.sorted { $0.clarity > $1.clarity }.prefix(5).map(\.rect)
    }

    /// The colour most of a normalized, top-left rect really is, or nil when no strong one covers much of it.
    func mainColor(in r: CGRect) -> String? {
        let x0 = min(max(Int(r.minX * CGFloat(width)), 0), width - 1), x1 = min(max(Int(r.maxX * CGFloat(width)), x0 + 1), width)
        let y0 = min(max(Int(r.minY * CGFloat(height)), 0), height - 1), y1 = min(max(Int(r.maxY * CGFloat(height)), y0 + 1), height)
        var counts: [String: Int] = [:]
        for y in y0..<y1 {
            for x in x0..<x1 {
                let i = (y * width + x) * 4
                if let name = strongColor(rgba[i], rgba[i + 1], rgba[i + 2], minSaturation: 0.45) { counts[name, default: 0] += 1 }
            }
        }
        guard let best = counts.max(by: { $0.value < $1.value }) else { return nil }
        return Double(best.value) > 0.25 * Double((x1 - x0) * (y1 - y0)) ? best.key : nil
    }

    /// Nil for dull colours, and for green and light blue, which are usually leaves and sky.
    private func strongColor(_ r8: UInt8, _ g8: UInt8, _ b8: UInt8, minSaturation: Double = 0.65) -> String? {
        let r = Double(r8), g = Double(g8), b = Double(b8)
        let high = max(r, g, b), low = min(r, g, b), range = high - low
        guard high > 120, range / high > minSaturation else { return nil }
        var hue = 0.0
        if high == r { hue = (g - b) / range } else if high == g { hue = 2 + (b - r) / range } else { hue = 4 + (r - g) / range }
        hue *= 60
        if hue < 0 { hue += 360 }
        switch hue {
        case ..<14, 345...: return "red"
        case ..<40: return "orange"
        case ..<60: return "yellow"
        case 225..<255: return "blue"
        case 255..<295: return "purple"
        case 295..<345: return "pink"
        default: return nil
        }
    }

    private struct Spread {
        var count = 0.0, sum = 0.0, squares = 0.0
        mutating func add(_ v: Double) { count += 1; sum += v; squares += v * v }
        var mean: Double { sum / count }
        var deviation: Double { max(squares / count - mean * mean, 0).squareRoot() }
    }
}
