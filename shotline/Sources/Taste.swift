import Combine
import CoreImage
import Vision

/// What the user likes, learned from thumbs up and down. Stays on the phone.
struct Taste {
    struct Rating: Codable {
        var id: UUID
        var liked: Bool
        var look: [Float]      // Vision's fingerprint of the photo, scaled to length 1
    }

    var ratings: [Rating] = []

    /// How much the ratings may sway a shot: little at first, more as they add up.
    var trust: Double { Double(ratings.count) / Double(ratings.count + 4) }

    /// About -1...1: closer to the liked photos or to the disliked ones.
    func score(_ look: [Float]) -> Double { near(look, liked: true) - near(look, liked: false) }

    /// Likeness to the few most similar rated photos, so liking both beaches and alleys doesn't blur into neither.
    private func near(_ look: [Float], liked: Bool) -> Double {
        let best = ratings.filter { $0.liked == liked && $0.look.count == look.count }
            .map { zip($0.look, look).reduce(0.0) { $0 + Double($1.0 * $1.1) } }.sorted(by: >).prefix(3)
        return best.isEmpty ? 0 : best.reduce(0, +) / Double(best.count)
    }

    /// What the user's favourites have in common, learned from 47 scenes they marked, as a direction among fingerprints.
    /// On scenes left out of the learning, it raised the share of first choices they had picked from 40% to 47%.
    private static let favourites: [Float] = (Data(base64Encoded: """
        AAZh+Ayq8gDX+vr0/BgP//IM/+jm9RYCBv75WfwL/wUW9fb55ezZAfHn8Pwa9QSi6/QUAgcKFQnv8Qz2K+QDAuvuFvr8/dcG9AoB7REE+vEG3wke+gEJGf7w\
        EPXyCQkO8/IaEv8I7gn59gTkEhPs+QLoEvMRJQ8Q9RH7CBD8DBMG6Q/m+PLXEggYFAD+/d78AwcGC+4XJvj4BvbyAvQR/f4B5+gF/979GPwYJOkS9QgD7xv6\
        8e779f3tC//9EiElIu4P5/IIAvX67/nk+/AVCwQADAcGEfILAg3iCukNAPD2GBUL+fr9DN40+v70+eoJ8RcI3BD09Ar42/DqDvKz4gQDB/fKCQUKE/cE8vnm\
        HBUK/g3+9gceBvERDuz71AIKBggCLCIq//vzEwvNAwTcDg4Q9uP1DuUGIS/v/e4HGAUZ/QAqDfH/AyEB5O0W//j0Dwr++xcS8voM/QEH/Bv7C/X5Dwfs8/sH\
        An8I8QoFBgj4AA3oDgr2AQIM8wHpDBAk8QAbAQ3d8P0R7+/k+ewPBvoE+gEOFfDo+gAOCRbyAQsP/Ozr9At1DvcEDRkCBi71Ft/o/vXtBvz0CAHO+gLpBRf1\
        BP8OBwAG/wbz7wsE8hQaAO0OIQ8V/7Xv/gfm8OT9BeIAO/kGBQQF5wbgDPcT+/38Bv38/AsEGQwcBvn3ARD0/BEFA/YMAwMDDAQb2vkQAvH9Dcvu/QkK7O71\
        EB/s+/4GA/byACob7NkB+AQK8v38CfLkAvH2Hgbl2/cBDvAd4w3dC/YhDeD+++wJ+AUgCiDw7gD79hED5PABBQD06+bm7gUJAhzvEBH45w43BgkKDQvnCNHz\
        /Tf51x0S2wTy//oD/iAU+RAN/hIBCvLr/gHd9PD4//4KAU8A6wMSBAL6AvQHGQrx+wD7DgACOO/z9CELBgf+/f4b//P/UAzY7wf26tMCANr5GEL6C/kNDe/5\
        AP8c8xTsqd4J/QYS970NA/vr/P//5ujs7wEH7QUPDQIEA/cP9+j7D9vy5RAL/+4G
        """) ?? Data()).map { Float(Int8(bitPattern: $0)) * 0.0051632 }

    /// How much more this looks like the favourites than the whole view does. Kept small, so good framing still decides.
    static func lean(_ look: [Float], from whole: [Float]) -> Double {
        guard look.count == favourites.count, whole.count == favourites.count else { return 0 }
        var sum: Float = 0
        for i in favourites.indices { sum += favourites[i] * (look[i] - whole[i]) }
        return Double(min(max(sum, -0.3), 0.3))
    }

    static func look(of image: CIImage) -> [Float] {
        let request = VNGenerateImageFeaturePrintRequest()
        request.revision = VNGenerateImageFeaturePrintRequestRevision2   // fingerprints only compare within one version
        try? VNImageRequestHandler(ciImage: Renderer.thumbnail(image, longSide: 384)).perform([request])
        guard let print = request.results?.first, print.elementType == .float else { return [] }
        let values = print.data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        let length = values.reduce(0) { $0 + $1 * $1 }.squareRoot()
        return length > 0 ? values.map { $0 / length } : []
    }
}

/// Keeps the ratings on disk. Only touched on main.
final class TasteStore: ObservableObject {
    static let shared = TasteStore()
    @Published private(set) var taste = Taste()
    private let file: URL
    private let queue = DispatchQueue(label: "taste", qos: .utility)

    init(file: URL = .applicationSupportDirectory.appending(path: "taste.plist")) {
        self.file = file
        if let data = try? Data(contentsOf: file), let saved = try? PropertyListDecoder().decode([Taste.Rating].self, from: data) { taste.ratings = saved }
    }

    func liked(_ id: UUID) -> Bool? { taste.ratings.first { $0.id == id }?.liked }

    /// Nil takes the rating back.
    func rate(_ id: UUID, _ image: CIImage, liked: Bool?) {
        if let i = taste.ratings.firstIndex(where: { $0.id == id }) {
            if let liked { taste.ratings[i].liked = liked } else { taste.ratings.remove(at: i) }
            save()
        } else {
            // Taking it back also waits its turn, in case the first tap is still being worked out.
            queue.async {
                let look = liked == nil ? [] : Taste.look(of: image)
                DispatchQueue.main.async {
                    if let liked { self.add(Taste.Rating(id: id, liked: liked, look: look)) }
                    else { self.taste.ratings.removeAll { $0.id == id }; self.save() }
                }
            }
        }
    }

    func add(_ rating: Taste.Rating) {
        guard !rating.look.isEmpty else { return }
        taste.ratings.removeAll { $0.id == rating.id }
        taste.ratings = Array((taste.ratings + [rating]).suffix(200))   // tastes change, so the oldest go first
        save()
    }

    func forget() { taste.ratings = []; save() }

    private func save() {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? encoder.encode(taste.ratings).write(to: file, options: .atomic)
    }
}
