import SwiftUI

@main
struct ShotlineApp: App {
    var body: some Scene {
        WindowGroup { CameraView().preferredColorScheme(.dark).tint(.accent) }
    }
}

extension Color { static let accent = Color(red: 1, green: 0.8, blue: 0.05) }
extension ShapeStyle where Self == Color { static var accent: Color { Color.accent } }

#if targetEnvironment(simulator)
/// The simulator has no camera, so it gets a drawn scene. Launch with `-demo guide|editor|...`.
enum Demo {
    static let screen = UserDefaults.standard.string(forKey: "demo")
    static let image: CIImage = {
        let size = CGSize(width: 900, height: 1200)
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let ui = UIGraphicsImageRenderer(size: size, format: format).image { c in
            let g = c.cgContext
            func fill(_ color: UIColor, _ path: UIBezierPath) { color.setFill(); path.fill() }
            let sky = CGGradient(colorsSpace: nil, colors: [UIColor(red: 0.15, green: 0.35, blue: 0.8, alpha: 1).cgColor,
                                                            UIColor(red: 0.6, green: 0.8, blue: 1, alpha: 1).cgColor] as CFArray, locations: nil)!
            g.drawLinearGradient(sky, start: .zero, end: CGPoint(x: 0, y: 600), options: [.drawsAfterEndLocation])
            fill(UIColor(red: 0.13, green: 0.25, blue: 0.1, alpha: 1), UIBezierPath(ovalIn: CGRect(x: -200, y: 480, width: 1300, height: 600)))
            fill(UIColor(red: 0.45, green: 0.6, blue: 0.2, alpha: 1), UIBezierPath(rect: CGRect(x: 0, y: 720, width: 900, height: 480)))
            let deer = UIColor(red: 0.6, green: 0.35, blue: 0.18, alpha: 1)
            fill(deer, UIBezierPath(ovalIn: CGRect(x: 300, y: 760, width: 150, height: 75)))
            fill(deer, UIBezierPath(ovalIn: CGRect(x: 270, y: 700, width: 60, height: 45)))
            fill(deer, UIBezierPath(rect: CGRect(x: 305, y: 725, width: 28, height: 70)))
            for x in [320, 345, 405, 425] { fill(deer, UIBezierPath(rect: CGRect(x: x, y: 810, width: 10, height: 80))) }
        }
        return CIImage(cgImage: ui.cgImage!)
    }()
}
#endif
