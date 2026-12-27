// Runs the shot finder and enhancer on real photos on a Mac: the iOS simulator's Vision models return placeholders.
import CoreImage
import Foundation
import Vision

for path in CommandLine.arguments.dropFirst() {
    let url = URL(filePath: path), name = url.lastPathComponent
    guard let image = (try? Data(contentsOf: url)).flatMap(Renderer.load) else { print("BESTSHOT cannot read \(name)"); continue }
    let start = Date()
    let full = CGRect(x: 0, y: 0, width: 1, height: 1)
    let shots = BestShot.find(in: image, visible: full, aspect: image.extent.width / image.extent.height, zoomRoom: 20, budget: 25,
                              spotted: { print("BESTSHOT  \(name) spotted \($0.map(\.name))") })
    let took = Date().timeIntervalSince(start)
    for (i, r) in shots.enumerated() {
        let c = r.crop, a = r.anchor
        print("BESTSHOT \(name) \(c.minX) \(c.minY) \(c.width) \(c.height) anchor \(a.minX) \(a.minY) \(a.width) \(a.height) #\(i + 1) score \(r.score)")
    }
    let px = Pixels(image)
    print("BESTSHOT  \(name) pops \(px.pops())")
    for r in shots { print("BESTSHOT  \(name) light \(px.light(in: r.crop))") }
    for (i, r) in shots.enumerated() { print("BESTSHOT  \(name) caption \(i + 1): \(r.sees) | \(r.why) | \(r.tip)") }
    let classify = VNClassifyImageRequest()
    try? VNImageRequestHandler(ciImage: image).perform([classify])
    let labels = (classify.results ?? []).filter { $0.confidence > 0.3 }.prefix(14).map { "\($0.identifier) \(String(format: "%.2f", $0.confidence))" }
    print("BESTSHOT  \(name) labels \(labels.joined(separator: ", "))")
    print("BESTSHOT  \(name) took \(took)")
    // Known slide: the same picture cropped 40 px right and 24 px down, so content moves left and up.
    let e = image.extent, w = e.width - 100, h = e.height - 100
    func window(_ x: CGFloat, _ y: CGFloat) -> CIImage {   // from the top left
        image.cropped(to: CGRect(x: x, y: e.maxY - y - h, width: w, height: h)).transformed(by: CGAffineTransform(translationX: -x, y: -(e.maxY - y - h)))
    }
    let slide = Motion.shift(from: window(20, 20), to: window(60, 44))
    print(String(format: "BESTSHOT  %@ slide %.1f %.1f, expected -40 -24", name, slide.width * w, slide.height * h))
    for s in BestShot.look(at: image).subjects {
        print(String(format: "BESTSHOT  %@ subject %.2f at %.2f %.2f size %.2f %.2f", name + " " + s.name, s.weight, s.rect.minX, s.rect.minY, s.rect.width, s.rect.height))
    }
    print("BESTSHOT  \(name) chosen \(Enhancer.best(for: image, style: .original).look.rawValue)")
}
