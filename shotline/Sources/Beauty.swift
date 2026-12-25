import CoreImage

/// A small copy of the scene, for measuring light and colour in hundreds of crops quickly.
struct Pixels {
    let width: Int, height: Int
    private let rgba: [UInt8]

    init(_ image: CIImage) {
        let small = Renderer.thumbnail(image, longSide: 200)
        width = max(Int(small.extent.width), 1); height = max(Int(small.extent.height), 1)
        var px = [UInt8](repeating: 0, count: width * height * 4)
        Renderer.context.render(small, toBitmap: &px, rowBytes: width * 4, bounds: CGRect(x: 0, y: 0, width: width, height: height),
                                format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        rgba = px
    }

    struct Light {
        var blown = 0.0, crushed = 0.0     // share of pixels with no detail left
        var contrast = 0.0, color = 0.0    // 0...1
        var messyEdge = 0.0                // 0...1: things sliced through by the top or bottom edge

        /// About -0.6...0.45: how good the light, colour and borders are.
        var score: Double {
            let lost = 0.8 * max(0, blown - 0.03) + 0.4 * max(0, crushed - 0.08)
            return 0.15 * contrast + 0.3 * color - min(lost, 0.35) - 0.3 * messyEdge
        }
    }

    /// Measures a normalized, top-left rect.
    func light(in r: CGRect) -> Light {
        let x0 = min(max(Int(r.minX * CGFloat(width)), 0), width - 1), x1 = min(max(Int(r.maxX * CGFloat(width)), x0 + 1), width)
        let y0 = min(max(Int(r.minY * CGFloat(height)), 0), height - 1), y1 = min(max(Int(r.maxY * CGFloat(height)), y0 + 1), height)
        var luma = Spread(), redGreen = Spread(), yellowBlue = Spread(), top = Spread(), bottom = Spread()
        var blown = 0.0, crushed = 0.0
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
        out.messyEdge = 0.7 * min(top.deviation / 60, 1) + 0.3 * min(bottom.deviation / 60, 1)
        return out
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
        return Double(best.value) > 0.15 * Double((x1 - x0) * (y1 - y0)) ? best.key : nil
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
        case ..<66: return "yellow"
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
