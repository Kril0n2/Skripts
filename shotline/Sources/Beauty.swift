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

    private struct Spread {
        var count = 0.0, sum = 0.0, squares = 0.0
        mutating func add(_ v: Double) { count += 1; sum += v; squares += v * v }
        var mean: Double { sum / count }
        var deviation: Double { max(squares / count - mean * mean, 0).squareRoot() }
    }
}
