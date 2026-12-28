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
