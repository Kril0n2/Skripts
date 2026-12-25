import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO

enum Look: String, CaseIterable, Identifiable {
    case original = "Original", cine = "CINE", honey = "HONEY", sienna = "SIENNA", arctic = "ARCTIC"
    case dusk = "DUSK", moss = "MOSS", mist = "MIST", noir = "NOIR"
    var id: String { rawValue }

    /// Black maps to `shadow` and white to `highlight`, after saturation and contrast.
    var recipe: (saturation: Float, contrast: Float, shadow: SIMD3<Float>, highlight: SIMD3<Float>)? {
        switch self {
        case .original: nil
        case .cine:   (0.92, 1.10, [0.00, 0.035, 0.06], [1.03, 0.99, 0.92])
        case .honey:  (1.05, 1.02, [0.05, 0.025, 0.00], [1.06, 1.00, 0.84])
        case .sienna: (0.78, 1.08, [0.07, 0.025, 0.01], [1.02, 0.92, 0.80])
        case .arctic: (0.85, 1.05, [0.00, 0.02, 0.06], [0.94, 1.00, 1.06])
        case .dusk:   (0.95, 1.00, [0.06, 0.02, 0.10], [1.04, 0.93, 0.95])
        case .moss:   (0.80, 1.04, [0.02, 0.045, 0.02], [0.98, 1.00, 0.88])
        case .mist:   (0.75, 0.88, [0.09, 0.09, 0.10], [0.98, 0.98, 0.98])
        case .noir:   (0.00, 1.25, [0.00, 0.00, 0.00], [1.00, 1.00, 1.00])
        }
    }
}

enum Border: String, CaseIterable, Identifiable {
    case none = "None", white = "White", black = "Black", polaroid = "Instant", square = "Square", specs = "Specs", date = "Date"
    var id: String { rawValue }
}

struct Edits: Equatable {
    var look = Look.original
    var strength = 1.0
    var auto = 0.0
    var exposure = 0.0, contrast = 0.0, highlights = 0.0, shadows = 0.0
    var saturation = 0.0, warmth = 0.0, sharpness = 0.0
    var grain = 0.0, vignette = 0.0, glow = 0.0, fade = 0.0, leak = 0.0
    var border = Border.none
}

enum Renderer {
    static let context = CIContext()
    static let colorSpace = CGColorSpace(name: CGColorSpace.displayP3)!

    /// Everything is relative to image size, so previews match the full-size save.
    static func render(_ source: CIImage, _ e: Edits) -> CIImage {
        let extent = source.extent
        let short = min(extent.width, extent.height)
        var image = source

        if e.auto > 0 {
            var better = image
            for f in image.autoAdjustmentFilters(options: [.enhance: true, .redEye: false, .crop: false, .level: false]) {
                f.setValue(better, forKey: kCIInputImageKey)
                better = f.outputImage ?? better
            }
            image = mix(better.cropped(to: extent), over: image, amount: e.auto)
        }
        if e.exposure != 0 {
            let f = CIFilter.exposureAdjust()
            f.inputImage = image; f.ev = Float(e.exposure * 2)
            image = f.outputImage!
        }
        if e.highlights != 0 || e.shadows != 0 {
            let f = CIFilter.highlightShadowAdjust()
            f.inputImage = image
            f.highlightAmount = Float(1 + e.highlights * 0.7)
            f.shadowAmount = Float(e.shadows)
            image = f.outputImage!.cropped(to: extent)
        }
        if e.warmth != 0 {
            let w = Float(e.warmth) * 0.12
            image = tone(image, shadow: .zero, highlight: [1 + w, 1, 1 - w])
        }
        if e.contrast != 0 || e.saturation != 0 {
            image = controls(image, saturation: Float(1 + e.saturation), contrast: Float(1 + e.contrast * 0.25))
        }
        if let r = e.look.recipe {
            let graded = tone(controls(image, saturation: r.saturation, contrast: r.contrast),
                              shadow: r.shadow, highlight: r.highlight)
            image = mix(graded, over: image, amount: e.strength)
        }
        if e.sharpness > 0 {
            let f = CIFilter.sharpenLuminance()
            f.inputImage = image.clampedToExtent()
            f.sharpness = Float(e.sharpness); f.radius = Float(short / 700)
            image = f.outputImage!.cropped(to: extent)
        }
        if e.fade > 0 {
            let v = Float(e.fade) * 0.16
            image = tone(image, shadow: [v, v, v], highlight: [1 - v / 3, 1 - v / 3, 1 - v / 3])
        }
        if e.glow > 0 {
            let f = CIFilter.bloom()
            f.inputImage = image.clampedToExtent()
            f.radius = Float(short * 0.02); f.intensity = Float(e.glow)
            image = f.outputImage!.cropped(to: extent)
        }
        if e.leak > 0 {
            let f = CIFilter.linearGradient()
            f.point0 = CGPoint(x: extent.minX, y: extent.maxY)
            f.point1 = CGPoint(x: extent.minX + extent.width * 0.55, y: extent.midY)
            f.color0 = CIColor(red: e.leak, green: e.leak * 0.35, blue: e.leak * 0.08)
            f.color1 = .black
            let s = CIFilter.screenBlendMode()
            s.inputImage = f.outputImage!.cropped(to: extent); s.backgroundImage = image
            image = s.outputImage!
        }
        if e.vignette > 0 {
            let f = CIFilter.radialGradient()
            let half = hypot(extent.width, extent.height) / 2
            f.center = CGPoint(x: extent.midX, y: extent.midY)
            f.radius0 = Float(half * 0.45); f.radius1 = Float(half * 1.05)
            f.color0 = CIColor(red: 0, green: 0, blue: 0, alpha: 0)
            f.color1 = CIColor(red: 0, green: 0, blue: 0, alpha: e.vignette * 0.85)
            image = f.outputImage!.cropped(to: extent).composited(over: image)
        }
        if e.grain > 0 {
            let scale = max(short / 1000, 0.5)
            let noise = CIFilter.colorMatrix()
            noise.inputImage = CIFilter.randomGenerator().outputImage!
                .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            // Alpha is the only evenly spread channel: colour gets divided by it, which skews bright.
            let even = CIVector(x: 0, y: 0, z: 0, w: 1)
            noise.rVector = even; noise.gVector = even; noise.bVector = even
            noise.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
            noise.biasVector = CIVector(x: 0, y: 0, z: 0, w: 1)
            let blend = CIFilter.softLightBlendMode()
            blend.inputImage = noise.outputImage!.cropped(to: extent); blend.backgroundImage = image
            image = mix(blend.outputImage!.cropped(to: extent), over: image, amount: e.grain * 0.5)
        }
        return framed(image.cropped(to: extent), e.border, tags: source.properties)
    }

    static func cgImage(_ image: CIImage) -> CGImage? {
        context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: colorSpace)
    }

    /// Mean colour as sRGB, 0...255 per channel.
    static func average(_ image: CIImage) -> [Int] {
        let f = CIFilter.areaAverage()
        f.inputImage = image; f.extent = image.extent
        var px = [UInt8](repeating: 0, count: 4)
        context.render(f.outputImage!, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                       format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        return px.map(Int.init)
    }

    /// Scaled down and rasterised, so slider drags don't decode the original each time.
    static func thumbnail(_ image: CIImage, longSide: CGFloat) -> CIImage {
        let scale = min(1, longSide / max(image.extent.width, image.extent.height))
        let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let whole = CGRect(x: 0, y: 0, width: floor(small.extent.width), height: floor(small.extent.height))
        guard let cg = context.createCGImage(small, from: whole, format: .RGBA8, colorSpace: colorSpace) else { return small }
        return CIImage(cgImage: cg).settingProperties(image.properties)
    }

    static func load(_ data: Data) -> CIImage? {
        CIImage(data: data, options: [.applyOrientationProperty: true]).map(atOrigin)
    }

    static func crop(_ image: CIImage, portraitAspect: CGFloat) -> CIImage {
        atOrigin(image.cropped(to: Geometry.centerCrop(image.extent, portraitAspect: portraitAspect)))
    }

    /// Full-size file. Keeps the date, lens and location tags of the source photo.
    static func encode(_ source: CIImage, _ edits: Edits) -> Data? {
        var tags = source.properties
        tags[kCGImagePropertyOrientation as String] = 1
        if var tiff = tags[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
            tiff[kCGImagePropertyTIFFOrientation as String] = 1
            tags[kCGImagePropertyTIFFDictionary as String] = tiff
        }
        let image = render(source, edits).settingProperties(tags)
        let quality = [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.95]
        return context.heifRepresentation(of: image, format: .RGBA8, colorSpace: colorSpace, options: quality)
            ?? context.jpegRepresentation(of: image, colorSpace: colorSpace, options: quality)
    }

    // MARK: Pieces

    private static func atOrigin(_ image: CIImage) -> CIImage {
        let moved = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        return moved.settingProperties(image.properties)
    }

    private static func controls(_ image: CIImage, saturation: Float, contrast: Float) -> CIImage {
        let f = CIFilter.colorControls()
        f.inputImage = image; f.saturation = saturation; f.contrast = contrast; f.brightness = 0
        return f.outputImage!
    }

    /// Remaps black to `shadow` and white to `highlight`, in gamma space so it looks even to the eye.
    private static func tone(_ image: CIImage, shadow s: SIMD3<Float>, highlight h: SIMD3<Float>) -> CIImage {
        let toGamma = CIFilter.linearToSRGBToneCurve()
        toGamma.inputImage = image
        let f = CIFilter.colorMatrix()
        f.inputImage = toGamma.outputImage
        f.rVector = CIVector(x: CGFloat(h.x - s.x), y: 0, z: 0, w: 0)
        f.gVector = CIVector(x: 0, y: CGFloat(h.y - s.y), z: 0, w: 0)
        f.bVector = CIVector(x: 0, y: 0, z: CGFloat(h.z - s.z), w: 0)
        f.biasVector = CIVector(x: CGFloat(s.x), y: CGFloat(s.y), z: CGFloat(s.z), w: 0)
        let toLinear = CIFilter.sRGBToneCurveToLinear()
        toLinear.inputImage = f.outputImage
        return toLinear.outputImage!
    }

    private static func mix(_ top: CIImage, over base: CIImage, amount: Double) -> CIImage {
        let f = CIFilter.mix()
        f.inputImage = top; f.backgroundImage = base; f.amount = Float(amount)
        return f.outputImage!
    }

    private static func framed(_ image: CIImage, _ border: Border, tags: [String: Any]) -> CIImage {
        let e = image.extent, unit = min(e.width, e.height)
        let canvas: CGRect
        switch border {
        case .none: return image
        case .date:
            guard let day = PhotoTags.day(tags) else { return image }
            let stamp = text(day, size: unit * 0.045, color: CIColor(red: 1, green: 0.5, blue: 0.1))
            return stamp.transformed(by: CGAffineTransform(translationX: e.maxX - stamp.extent.maxX - unit * 0.05, y: e.minY + unit * 0.05 - stamp.extent.minY))
                .composited(over: image)
        case .specs:
            let m = unit * 0.035, foot = unit * 0.15
            canvas = CGRect(x: e.minX - m, y: e.minY - foot, width: e.width + 2 * m, height: e.height + m + foot)
        case .white, .black: canvas = e.insetBy(dx: -unit * 0.02, dy: -unit * 0.02)
        case .polaroid:
            let m = unit * 0.05
            canvas = CGRect(x: e.minX - m, y: e.minY - unit * 0.2, width: e.width + 2 * m, height: e.height + m + unit * 0.2)
        case .square:
            let side = max(e.width, e.height) * 1.06
            canvas = CGRect(x: e.midX - side / 2, y: e.midY - side / 2, width: side, height: side)
        }
        let paper = CIImage(color: border == .black ? .black : .white).cropped(to: canvas.integral)
        var out = image.composited(over: paper)
        if border == .specs {
            func put(_ words: String, size: CGFloat, gray: CGFloat, y: CGFloat) {
                let line = text(words, size: size, color: CIColor(red: gray, green: gray, blue: gray))
                out = line.transformed(by: CGAffineTransform(translationX: e.midX - line.extent.midX, y: y - line.extent.midY)).composited(over: out)
            }
            let settings = PhotoTags.settings(tags)
            put("Shot on \(PhotoTags.camera(tags))", size: unit * 0.034, gray: 0.1, y: e.minY - unit * (settings.isEmpty ? 0.075 : 0.058))
            if !settings.isEmpty { put(settings, size: unit * 0.025, gray: 0.45, y: e.minY - unit * 0.104) }
        }
        return out
    }

    private static func text(_ words: String, size: CGFloat, color: CIColor) -> CIImage {
        let f = CIFilter.textImageGenerator()
        f.text = words; f.fontName = "HelveticaNeue-Medium"; f.fontSize = Float(size); f.scaleFactor = 1
        guard let letters = f.outputImage else { return CIImage.empty() }
        // Only the letters' shape is used, so any colour works.
        let blend = CIFilter.blendWithAlphaMask()
        blend.inputImage = CIImage(color: color).cropped(to: letters.extent)
        blend.backgroundImage = CIImage(color: .clear).cropped(to: letters.extent)
        blend.maskImage = letters
        return blend.outputImage ?? letters
    }
}

/// Reads the camera's own notes for the Specs and Date frames.
enum PhotoTags {
    private static func exif(_ tags: [String: Any]) -> [String: Any] { tags[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:] }

    static func camera(_ tags: [String: Any]) -> String {
        let tiff = tags[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
        return tiff?[kCGImagePropertyTIFFModel as String] as? String ?? "iPhone"
    }

    /// "24mm  f/1.8  1/120s  ISO 100", leaving out whatever is missing.
    static func settings(_ tags: [String: Any]) -> String {
        let e = exif(tags)
        var parts: [String] = []
        if let mm = e[kCGImagePropertyExifFocalLenIn35mmFilm as String] as? NSNumber { parts.append("\(mm.intValue)mm") }
        if let f = e[kCGImagePropertyExifFNumber as String] as? NSNumber { parts.append(String(format: "f/%.1f", f.doubleValue)) }
        if let t = (e[kCGImagePropertyExifExposureTime as String] as? NSNumber)?.doubleValue, t > 0 {
            parts.append(t < 0.5 ? "1/\(Int((1 / t).rounded()))s" : String(format: "%.1fs", t))
        }
        if let iso = (e[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first { parts.append("ISO \(iso.intValue)") }
        return parts.joined(separator: "  ")
    }

    /// "12 25 '26" from "2026:12:25 13:46:00".
    static func day(_ tags: [String: Any]) -> String? {
        let taken = exif(tags)[kCGImagePropertyExifDateTimeOriginal as String] as? String
        let parts = (taken ?? "").prefix(10).split(separator: ":")
        guard parts.count == 3, let month = Int(parts[1]), let day = Int(parts[2]) else { return nil }
        return "\(month) \(day) '\(parts[0].suffix(2))"
    }
}
