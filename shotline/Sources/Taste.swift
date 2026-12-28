import Accelerate
import Combine
import CoreImage
import Vision

/// What the user likes, learned from the scenes they marked and their thumbs up and down. Ratings stay on the phone.
struct Taste {
    struct Rating: Codable {
        var id: UUID
        var liked: Bool
        var look: [Float]      // Vision's fingerprint of the photo, scaled to length 1
    }

    var ratings: [Rating] = []

    /// What the liked photos have in common and the disliked ones don't, as a direction among fingerprints.
    /// Every thumb counts as much as one of the scenes marked by hand, and it's all learned afresh together (ridge regression).
    var direction: [Float] {
        let average = Favourites.average
        let thumbs = ratings.filter { $0.look.count == average.count }
            .map { $0.liked ? vDSP.subtract($0.look, average) : vDSP.subtract(average, $0.look) }
        let rows = Favourites.marks + thumbs, n = rows.count
        guard n > 0 else { return average.map { _ in 0 } }
        var likeness = [[Float]](repeating: [Float](repeating: 0, count: n), count: n)
        for i in 0..<n {
            for j in 0...i {
                likeness[i][j] = vDSP.dot(rows[i], rows[j])
                likeness[j][i] = likeness[i][j]
            }
        }
        let ridge = 2 * (0..<n).reduce(Float(0)) { $0 + likeness[$1][$1] } / Float(n)
        for i in 0..<n { likeness[i][i] += ridge }
        // Conjugate gradients: how much each row matters.
        var share = [Float](repeating: 0, count: n), left = [Float](repeating: 1, count: n)
        var step = left, size = vDSP.dot(left, left)
        for _ in 0..<60 where size > 1e-6 {
            let along = likeness.map { vDSP.dot($0, step) }
            let pace = size / vDSP.dot(step, along)
            share = vDSP.add(share, vDSP.multiply(pace, step))
            left = vDSP.subtract(left, vDSP.multiply(pace, along))
            let next = vDSP.dot(left, left)
            step = vDSP.add(left, vDSP.multiply(next / size, step))
            size = next
        }
        var sum = [Float](repeating: 0, count: average.count)
        for i in 0..<n { sum = vDSP.add(sum, vDSP.multiply(share[i], rows[i])) }
        let length = vDSP.dot(sum, sum).squareRoot()
        return length > 0 ? vDSP.multiply(2.981 / length, sum) : sum
    }

    /// How much more to the user's taste this looks than the whole view does. Kept small, so good framing still decides.
    static func lean(_ look: [Float], from whole: [Float], along direction: [Float]) -> Double {
        guard look.count == direction.count, whole.count == direction.count else { return 0 }
        return Double(min(max(vDSP.dot(direction, vDSP.subtract(look, whole)), -0.3), 0.3))
    }

    /// 0...1: how surely this is a shot that already got a thumbs down.
    func rejects(_ look: [Float]) -> Double {
        let closest = ratings.filter { !$0.liked && $0.look.count == look.count }.map { vDSP.dot($0.look, look) }.max() ?? 0
        return Double(min(max((closest - 0.86) / 0.1, 0), 1))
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
                    else { self.remove(id) }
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

    func remove(_ id: UUID) { taste.ratings.removeAll { $0.id == id }; save() }

    func forget() { taste.ratings = []; save() }

    private func save() {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? encoder.encode(taste.ratings).write(to: file, options: .atomic)
    }
}
