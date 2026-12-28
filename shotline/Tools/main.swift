// Runs the shot finder and enhancer on real photos on a Mac: the iOS simulator's Vision models return placeholders.
import CoreImage
import Foundation
import Vision

// `--taste liked... -- disliked... -- others...` shows how the others score once the first two groups are rated.
if CommandLine.arguments.dropFirst().first == "--taste" {
    let groups = CommandLine.arguments.dropFirst(2).split(separator: "--", omittingEmptySubsequences: false).map { $0.map { path in
        (name: URL(filePath: path).lastPathComponent, look: (try? Data(contentsOf: URL(filePath: path))).flatMap(Renderer.load).map(Taste.look) ?? [])
    } }
    let taste = Taste(ratings: groups[0].map { Taste.Rating(id: UUID(), liked: true, look: $0.look) } + groups[1].map { Taste.Rating(id: UUID(), liked: false, look: $0.look) })
    for x in groups[2] { print("BESTSHOT  taste \(x.name) \(taste.score(x.look))") }
    exit(0)
}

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
    print("BESTSHOT  \(name) glance \(BestShot.glance(at: Renderer.thumbnail(image, longSide: 640)))")
    let soft = image.clampedToExtent().applyingGaussianBlur(sigma: 2).cropped(to: image.extent)
    if let a = Renderer.encode(soft, Edits()), let b = Renderer.encode(image, Edits()) { print("BESTSHOT  \(name) sharpest of blurred, real, blurred: \(BestFrame.pick([a, b, a]))") }
    let px = Pixels(image)
    print("BESTSHOT  \(name) pops \(px.pops())")
    print("BESTSHOT  \(name) horizon \(String(describing: px.horizon()))")
    print("BESTSHOT  \(name) loners \(Pixels(image, longSide: 400).loners())")
    print("BESTSHOT  \(name) lines \(String(describing: px.leadingLines()))")
    for r in shots { print("BESTSHOT  \(name) light \(px.light(in: r.crop)) \(px.layout(in: r.crop)) symmetry \(px.symmetry(in: r.crop))") }
    for (i, r) in shots.enumerated() { print("BESTSHOT  \(name) caption \(i + 1): \(r.sees) | \(r.why) | \(r.tip) | \(r.move)") }
    let classify = VNClassifyImageRequest()
    try? VNImageRequestHandler(ciImage: image).perform([classify])
    let labels = (classify.results ?? []).filter { $0.confidence > 0.3 }.prefix(14).map { "\($0.identifier) \(String(format: "%.2f", $0.confidence))" }
    print("BESTSHOT  \(name) labels \(labels.joined(separator: ", "))")
    print("BESTSHOT  \(name) took \(took)")
    for s in BestShot.look(at: image).subjects {
        print(String(format: "BESTSHOT  %@ subject %.2f at %.2f %.2f size %.2f %.2f", name + " " + s.name, s.weight, s.rect.minX, s.rect.minY, s.rect.width, s.rect.height))
    }
    print("BESTSHOT  \(name) chosen \(Enhancer.best(for: image, style: .original).look.rawValue)")
}
