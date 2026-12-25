// Runs the shot finder and enhancer on real photos on a Mac: the iOS simulator's Vision models return placeholders.
import CoreImage
import Foundation

for path in CommandLine.arguments.dropFirst() {
    let url = URL(filePath: path), name = url.lastPathComponent
    guard let image = (try? Data(contentsOf: url)).flatMap(Renderer.load) else { print("BESTSHOT cannot read \(name)"); continue }
    let start = Date()
    let full = CGRect(x: 0, y: 0, width: 1, height: 1)
    guard let r = BestShot.find(in: image, visible: full, aspect: 0.75, zoomRoom: 20, budget: 30) else { print("BESTSHOT none \(name)"); continue }
    let took = Date().timeIntervalSince(start)
    let c = r.crop, a = r.anchor
    print("BESTSHOT \(name) \(c.minX) \(c.minY) \(c.width) \(c.height) anchor \(a.minX) \(a.minY) \(a.width) \(a.height)")
    print("BESTSHOT  \(name) took \(took) whole-frame appeal \(BestShot.appeal(of: image))")
    for s in BestShot.subjects(in: image) {
        print(String(format: "BESTSHOT  %@ subject %.2f at %.2f %.2f size %.2f %.2f", name, s.weight, s.rect.minX, s.rect.minY, s.rect.width, s.rect.height))
    }
    let small = Renderer.thumbnail(image, longSide: 512)
    for look in Look.allCases {
        let e = Edits(look: look, strength: 0.45, auto: 1, sharpness: 0.25, vignette: 0.12)
        print(String(format: "BESTSHOT  %@ %@ %.3f", name, look.rawValue, BestShot.appeal(of: Renderer.render(small, e))))
    }
    print("BESTSHOT  \(name) chosen \(Enhancer.best(for: image, style: .original).look.rawValue)")
}
