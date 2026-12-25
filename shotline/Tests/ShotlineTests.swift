import CoreImage
import XCTest
@testable import Shotline

final class ShotlineTests: XCTestCase {
    let view = CGSize(width: 400, height: 533)

    func testViewAndCameraCoordinatesRoundTrip() {
        let source = CGSize(width: 1080, height: 1440)
        let square = CGSize(width: 400, height: 400)
        let r = CGRect(x: 50, y: 60, width: 70, height: 80)
        let back = Geometry.viewRect(normalized: Geometry.normalizedRect(view: r, source: source, view: square), source: source, view: square)
        XCTAssertEqual(back.minX, r.minX, accuracy: 0.01)
        XCTAssertEqual(back.maxY, r.maxY, accuracy: 0.01)
        // A square preview hides the top of a 3:4 image, so its top edge isn't 0.
        XCTAssertEqual(Geometry.normalizedRect(view: .zero, source: source, view: square).minY, 0.125, accuracy: 0.001)
    }

    func testDraggedBoxKeepsShapeAndStaysInside() {
        for p in [CGPoint(x: 900, y: 900), CGPoint(x: -50, y: 20), CGPoint(x: 210, y: 500)] {
            let b = Geometry.box(anchor: CGPoint(x: 200, y: 300), to: p, aspect: 0.75, in: view)
            XCTAssertEqual(b.width / b.height, 0.75, accuracy: 0.001)
            XCTAssertTrue(CGRect(origin: .zero, size: view).insetBy(dx: -0.01, dy: -0.01).contains(b))
        }
    }

    func testZoomFillsFrameAndRespectsLimit() {
        let box = CGSize(width: 40, height: 53.3)
        XCTAssertEqual(Geometry.targetZoom(current: 0.5, box: box, view: view, max: 20), 5, accuracy: 0.01)
        XCTAssertEqual(Geometry.targetZoom(current: 4, box: box, view: view, max: 20), 20)
    }

    func testAlignmentIsTighterForSmallBoxes() {
        let c = CGPoint(x: 215, y: 266)
        XCTAssertTrue(Geometry.isAligned(center: c, box: CGSize(width: 150, height: 200), view: view))
        XCTAssertFalse(Geometry.isAligned(center: c, box: CGSize(width: 30, height: 40), view: view))
    }

    func testZoomLabels() {
        XCTAssertEqual(CameraView.label(0.5), ".5x")
        XCTAssertEqual(CameraView.label(2), "2x")
        XCTAssertEqual(CameraView.label(7.8), "7.8x")
        XCTAssertEqual(Geometry.nearestPreset(to: 7.8, in: [0.5, 1, 2, 4, 8]), 8)
    }

    func testCropTurnsOverForLandscape() {
        XCTAssertEqual(Geometry.centerCrop(CGRect(x: 0, y: 0, width: 4000, height: 3000), portraitAspect: 9 / 16.0).height, 2250, accuracy: 1)
        XCTAssertEqual(Geometry.centerCrop(CGRect(x: 0, y: 0, width: 3000, height: 4000), portraitAspect: 9 / 16.0).width, 2250, accuracy: 1)
    }

    // MARK: Rendering

    private let gray = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)!)
        .cropped(to: CGRect(x: 0, y: 0, width: 300, height: 400))

    private func average(_ image: CIImage) -> [Int] {
        let avg = image.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: image.extent)])
        var px = [UInt8](repeating: 0, count: 4)
        Renderer.context.render(avg, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                                format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        return px.map(Int.init)
    }

    func testNoEditsLeavesPhotoAlone() { XCTAssertEqual(average(Renderer.render(gray, Edits())), average(gray)) }

    func testEveryControlDoesSomethingSane() {
        let base = average(gray)
        XCTAssertGreaterThan(average(Renderer.render(gray, Edits(exposure: 0.5)))[0], base[0] + 20)
        let warm = average(Renderer.render(gray, Edits(warmth: 1)))
        XCTAssertGreaterThan(warm[0], warm[2] + 10)
        XCTAssertLessThan(average(Renderer.render(gray, Edits(vignette: 1)))[0], base[0])
        XCTAssertGreaterThan(average(Renderer.render(gray, Edits(leak: 1)))[0], base[0])
        // Grain adds texture without a big brightness shift.
        XCTAssertEqual(average(Renderer.render(gray, Edits(grain: 1)))[0], base[0], accuracy: 25)
    }

    func testLooksKeepSizeOpacityAndBrightness() {
        for look in Look.allCases {
            let out = Renderer.render(gray, Edits(look: look)), a = average(out)
            XCTAssertEqual(out.extent, gray.extent, look.rawValue)
            XCTAssertEqual(a[3], 255, look.rawValue)
            XCTAssertTrue((85...175).contains(a[1]), "\(look.rawValue) \(a)")
        }
    }

    func testBordersAddPaper() {
        XCTAssertGreaterThan(Renderer.render(gray, Edits(border: .polaroid)).extent.height, 450)
        let square = Renderer.render(gray, Edits(border: .square)).extent
        XCTAssertEqual(square.width, square.height, accuracy: 1)
    }

    func testSavedFileIsFullSize() throws {
        let data = try XCTUnwrap(Renderer.encode(gray, Edits(look: .cine)))
        XCTAssertEqual(Renderer.load(data)?.extent.size, gray.extent.size)
    }
}
