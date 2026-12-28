import CoreImage
import ImageIO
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

    private func average(_ image: CIImage) -> [Int] { Renderer.average(image) }

    func testNoEditsLeavesPhotoAlone() { XCTAssertEqual(average(Renderer.render(gray, Edits())), average(gray)) }

    func testEveryControlDoesSomethingSane() {
        let base = average(gray)
        XCTAssertGreaterThan(average(Renderer.render(gray, Edits(exposure: 0.5)))[0], base[0] + 20)
        let warm = average(Renderer.render(gray, Edits(warmth: 1)))
        XCTAssertGreaterThan(warm[0], warm[2] + 10)
        XCTAssertLessThan(average(Renderer.render(gray, Edits(vignette: 1)))[0], base[0])
        XCTAssertGreaterThan(average(Renderer.render(gray, Edits(leak: 1)))[0], base[0])
        // Grain adds texture without a big brightness shift.
        XCTAssertEqual(average(Renderer.render(gray, Edits(grain: 1)))[0], base[0], accuracy: 10)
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

    func testAutoBrightensADullPhoto() {
        let dull = Renderer.render(Demo.image, Edits(exposure: -0.8))
        let fixed = Renderer.render(dull, Edits(auto: 1))
        XCTAssertEqual(fixed.extent, dull.extent)
        XCTAssertGreaterThan(average(fixed)[1], average(dull)[1])
    }

    // MARK: Best shot

    func testCandidatesKeepShapeAndStayInside() {
        let area = CGRect(x: 0, y: 150, width: 900, height: 900)
        let all = BestShot.candidates(subjects: [CGRect(x: 850, y: 160, width: 40, height: 60)], in: area, aspect: 0.75, minWidth: 60)
        XCTAssertGreaterThan(all.count, 15)
        for c in all {
            XCTAssertEqual(c.width / c.height, 0.75, accuracy: 0.001)
            XCTAssertTrue(area.insetBy(dx: -0.01, dy: -0.01).contains(c))
        }
    }

    func testCompositionPrefersAWholeSubject() {
        let area = CGRect(x: 0, y: 0, width: 900, height: 1200)
        let deer = [BestShot.Subject(rect: CGRect(x: 300, y: 700, width: 150, height: 190), weight: 0.4)]
        let good = BestShot.composition(CGRect(x: 250, y: 640, width: 260, height: 346), subjects: deer, area: area)
        XCTAssertGreaterThan(good, BestShot.composition(CGRect(x: 380, y: 640, width: 260, height: 346), subjects: deer, area: area))
        XCTAssertGreaterThan(good, BestShot.composition(CGRect(x: 50, y: 100, width: 800, height: 1066), subjects: deer, area: area))
    }

    func testABuildingTooBigToFitBeatsEmptyScenery() {
        let area = CGRect(x: 0, y: 0, width: 640, height: 427)
        let tower = [BestShot.Subject(rect: CGRect(x: 58, y: 30, width: 312, height: 397), weight: 0.35)]
        let close = BestShot.composition(CGRect(x: 60, y: 20, width: 384, height: 256), subjects: tower, area: area)
        XCTAssertGreaterThan(close, BestShot.composition(CGRect(x: 355, y: 118, width: 285, height: 190), subjects: tower, area: area) + 0.2)
    }

    func testClippingAFaceCostsMoreThanAGroupGains() {
        let area = CGRect(x: 0, y: 0, width: 900, height: 1200)
        let two = [200, 420].map { BestShot.Subject(rect: CGRect(x: $0, y: 400, width: 100, height: 120), weight: BestShot.faceWeight, name: "person") }
        let both = BestShot.composition(CGRect(x: 100, y: 200, width: 520, height: 693), subjects: two, area: area)
        XCTAssertGreaterThan(both, BestShot.composition(CGRect(x: -50, y: 200, width: 520, height: 693), subjects: two, area: area))
    }

    func testReasonsMatchTheFraming() {
        let crop = CGRect(x: 100, y: 100, width: 300, height: 400)
        let middle = CGRect(x: 175, y: 200, width: 150, height: 200), small = CGRect(x: 180, y: 300, width: 40, height: 50)
        XCTAssertEqual(BestShot.reasons(crop: crop, subject: middle, faces: 0, clipped: false), "Centered · fills the frame")
        XCTAssertEqual(BestShot.reasons(crop: crop, subject: small, faces: 0, clipped: false), "On the thirds line · room to breathe")
        XCTAssertEqual(BestShot.reasons(crop: crop, subject: middle, faces: 2, clipped: false), "Everyone's in frame · centered")
        XCTAssertEqual(BestShot.reasons(crop: crop, subject: nil, faces: 0, clipped: true), "Top photo score")
    }

    func testFindReturnsAUsableShot() throws {
        let start = Date()
        let all = BestShot.find(in: Demo.image, visible: CGRect(x: 0, y: 0, width: 1, height: 1), aspect: 0.75, zoomRoom: 20)
        let r = try XCTUnwrap(all.first)
        XCTAssertLessThanOrEqual(all.count, 3)
        XCTAssertEqual(all.map(\.score), all.map(\.score).sorted(by: >))
        print("BESTSHOT crop \(r.crop) anchor \(r.anchor) took \(Date().timeIntervalSince(start)) appeal \(BestShot.appeal(of: Demo.image))")
        XCTAssertTrue(CGRect(x: -0.001, y: -0.001, width: 1.002, height: 1.002).contains(r.crop))
        XCTAssertLessThan(r.crop.width, 0.9)
    }

    func testSavedFileIsFullSize() throws {
        let data = try XCTUnwrap(Renderer.encode(gray, Edits(look: .cine)))
        XCTAssertEqual(Renderer.load(data)?.extent.size, gray.extent.size)
    }

    func testTitleNamesWhatWasDetected() {
        func seen(_ name: String, _ weight: Double, x: CGFloat = 0) -> BestShot.Subject {
            BestShot.Subject(rect: CGRect(x: x, y: 0, width: 0.2, height: 0.2), weight: weight, name: name)
        }
        let face = seen("person", BestShot.faceWeight), body = seen("person", 0.3), dog = seen("dog", 0.4)
        XCTAssertEqual(BestShot.title([face, body, dog]), "Person & dog")
        XCTAssertEqual(BestShot.title([face, face, body]), "2 people")
        XCTAssertNil(BestShot.title([seen("", 0.35)]))
        // A cut-out and a body box around the same person become one named subject.
        let merged = BestShot.distinct([seen("", 0.35), body])
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged.first?.name, "person")
    }

    func testDirectionsPointAtTheBox() {
        func way(_ x: CGFloat, _ y: CGFloat) -> String {
            Geometry.direction(center: CGPoint(x: x, y: y), box: CGSize(width: 100, height: 133), view: view)
        }
        XCTAssertEqual(way(330, 280), "Move your phone right")
        XCTAssertEqual(way(60, 280), "Move your phone left")
        XCTAssertEqual(way(210, 60), "Move your phone up")
        XCTAssertEqual(way(210, 480), "Move your phone down")
        XCTAssertEqual(way(330, 400), "Move your phone right & down")
        XCTAssertEqual(way(202, 268), "Centered. Hold it there…")
    }

    func testTipMatchesTheLight() {
        XCTAssertEqual(BestShot.tip(for: [20, 20, 20, 255]), "Low light. Hold very still.")
        XCTAssertTrue(BestShot.tip(for: [200, 140, 90, 255]).hasPrefix("Warm"))
        XCTAssertTrue(BestShot.tip(for: [90, 130, 190, 255]).hasPrefix("Cool"))
        XCTAssertTrue(BestShot.tip(for: [240, 240, 240, 255]).hasPrefix("Very bright"))
        XCTAssertTrue(BestShot.tip(for: [128, 128, 128, 255]).hasPrefix("Nice"))
    }

    func testLightMeasuresColorAndCleanEdges() {
        let sky = CIImage(color: CIColor(red: 0.3, green: 0.6, blue: 1)).cropped(to: CGRect(x: 0, y: 0, width: 200, height: 200))
        let tree = CIImage(color: CIColor(red: 0.05, green: 0.15, blue: 0.02)).cropped(to: CGRect(x: 80, y: 0, width: 40, height: 140))
        let p = Pixels(tree.composited(over: sky))
        let sliced = p.light(in: CGRect(x: 0, y: 0.5, width: 1, height: 0.5)), whole = p.light(in: CGRect(x: 0, y: 0, width: 1, height: 1))
        XCTAssertGreaterThan(sliced.messyEdge, whole.messyEdge + 0.3)
        XCTAssertGreaterThan(whole.score, sliced.score)
        XCTAssertGreaterThan(whole.color, Pixels(gray).light(in: CGRect(x: 0, y: 0, width: 1, height: 1)).color + 0.2)
        let white = Pixels(CIImage(color: .white).cropped(to: sky.extent)).light(in: CGRect(x: 0, y: 0, width: 1, height: 1))
        XCTAssertEqual(white.blown, 1, accuracy: 0.01)
        XCTAssertLessThan(white.score, 0)
    }

    func testASplashOfRareColorIsFound() throws {
        let sea = CIImage(color: CIColor(red: 0.1, green: 0.25, blue: 0.35)).cropped(to: CGRect(x: 0, y: 0, width: 200, height: 200))
        let buoy = CIImage(color: CIColor(red: 1, green: 0.4, blue: 0.05)).cropped(to: CGRect(x: 140, y: 40, width: 24, height: 20))
        let pop = try XCTUnwrap(Pixels(buoy.composited(over: sea)).pops().first)
        XCTAssertEqual(pop.color, "orange")
        XCTAssertEqual(Pixels(buoy.composited(over: sea)).mainColor(in: pop.rect), "orange")
        XCTAssertNil(Pixels(buoy.composited(over: sea)).mainColor(in: CGRect(x: 0, y: 0, width: 1, height: 1)))
        XCTAssertEqual(pop.rect.midX, 0.76, accuracy: 0.02)
        XCTAssertEqual(pop.rect.midY, 0.75, accuracy: 0.02)
        XCTAssertTrue(Pixels(buoy).pops().isEmpty)   // orange everywhere doesn't stand out
    }

    func testPlacementFollowsThirdsAndSymmetry() {
        let crop = CGRect(x: 0, y: 0, width: 300, height: 400)
        func at(_ x: CGFloat, _ y: CGFloat, _ symmetry: Double = 0) -> Double {
            BestShot.placement(of: CGRect(x: 300 * x - 30, y: 400 * y - 40, width: 60, height: 80), in: crop, symmetry: symmetry)
        }
        XCTAssertEqual(at(1 / 3, 1 / 3), 1, accuracy: 0.01)
        XCTAssertEqual(at(0.618, 0.382), 1, accuracy: 0.01)
        XCTAssertGreaterThan(at(1 / 3, 0.5), at(0.5, 0.5))
        XCTAssertEqual(at(0.5, 0.5, 1), 1, accuracy: 0.01)
        XCTAssertLessThan(at(0.12, 0.1, 1), 0.1)
    }

    func testSymmetryAndHorizon() throws {
        let sky = CIImage(color: CIColor(red: 0.6, green: 0.7, blue: 0.9)).cropped(to: CGRect(x: 0, y: 0, width: 200, height: 200))
        let sea = CIImage(color: CIColor(red: 0.1, green: 0.2, blue: 0.3)).cropped(to: CGRect(x: 0, y: 0, width: 200, height: 70))
        let view = sea.composited(over: sky), whole = CGRect(x: 0, y: 0, width: 1, height: 1)
        XCTAssertEqual(try XCTUnwrap(Pixels(view).horizon()), 0.65, accuracy: 0.03)
        XCTAssertNil(Pixels(sky).horizon())
        let tree = CIImage(color: .black).cropped(to: CGRect(x: 10, y: 0, width: 60, height: 200))
        let tower = CIImage(color: .black).cropped(to: CGRect(x: 70, y: 0, width: 60, height: 160))
        XCTAssertEqual(Pixels(view).symmetry(in: whole), 0)   // nothing there to be symmetrical
        XCTAssertGreaterThan(Pixels(tower.composited(over: view)).symmetry(in: whole), 0.9)
        XCTAssertLessThan(Pixels(tree.composited(over: view)).symmetry(in: whole), 0.4)
    }

    func testSpacePatternsAndDepthAreMeasured() {
        let size = CGRect(x: 0, y: 0, width: 200, height: 150), whole = CGRect(x: 0, y: 0, width: 1, height: 1)
        func layer(_ color: CIColor, _ r: CGRect, over back: CIImage) -> CIImage { CIImage(color: color).cropped(to: r).composited(over: back) }
        let sky = CIImage(color: CIColor(red: 0.5, green: 0.7, blue: 0.9)).cropped(to: size)
        XCTAssertGreaterThan(Pixels(layer(.white, CGRect(x: 90, y: 70, width: 16, height: 10), over: sky)).layout(in: whole).space, 0.9)
        var columns = sky, land = layer(CIColor(red: 0.2, green: 0.35, blue: 0.2), CGRect(x: 0, y: 0, width: 200, height: 100), over: sky)
        for x in stride(from: 0, to: 200, by: 26) { columns = layer(.black, CGRect(x: x, y: 0, width: 13, height: 150), over: columns) }
        XCTAssertGreaterThan(Pixels(columns).layout(in: whole).pattern, 0.8)
        XCTAssertEqual(Pixels(land).layout(in: whole).pattern, 0)
        XCTAssertEqual(Pixels(land).layout(in: whole).depth, 0)   // nothing in front
        land = layer(CIColor(red: 0.8, green: 0.6, blue: 0.3), CGRect(x: 0, y: 0, width: 200, height: 48), over: land)
        for x in stride(from: 0, to: 200, by: 50) { land = layer(.black, CGRect(x: x, y: 0, width: 17, height: 40), over: land) }
        XCTAssertGreaterThan(Pixels(land).layout(in: whole).depth, 0.8)
    }

    func testNatureMood() {
        XCTAssertGreaterThan(Pixels.mood(dark: 0.25, contrast: 0.23, chroma: 0.12), Pixels.mood(dark: 0, contrast: 0.15, chroma: 0.3))
        XCTAssertEqual(Pixels.mood(dark: 0.8, contrast: 0.2, chroma: 0.1), 0)   // just black
        XCTAssertTrue(BestShot.isNature(["water_body": 0.9, "land": 0.8]))
        XCTAssertFalse(BestShot.isNature(["land": 0.9, "people": 0.8]))
        XCTAssertFalse(BestShot.isNature(["water_body": 0.9, "structure": 0.9]))
    }

    func testBoldSlicesNeedLinesAndColor() throws {
        var layout = Pixels.Layout()
        layout.diagonal = 0.49; layout.harmony = 0.99; layout.oneSided = 0.5
        let liked = try XCTUnwrap(BestShot.bold(layout, light: 0.27, looks: 0.74))
        XCTAssertNil(BestShot.bold(layout, light: 0.27, looks: 0.6))   // flat, and not special enough
        layout.depth = 0.9
        XCTAssertGreaterThan(try XCTUnwrap(BestShot.bold(layout, light: 0.27, looks: 0.74)), liked)
        layout.oneSided = 0.05
        XCTAssertNil(BestShot.bold(layout, light: 0.27, looks: 0.74))  // no view past it
        layout.oneSided = 0.5
        XCTAssertNil(BestShot.bold(layout, light: 0.27, looks: 0.2))   // doesn't look good
        layout.diagonal = 0.1
        XCTAssertNil(BestShot.bold(layout, light: 0.27, looks: 0.7))   // no strong lines
    }

    func testPortraitRules() {
        let crop = CGRect(x: 0, y: 0, width: 1, height: 1)
        func rules(_ x: CGFloat, _ y: CGFloat, facing: Double = 0, joints: [CGPoint] = [], horizon: CGFloat? = nil) -> [String: Double] {
            BestShot.portrait(.init(faces: [.init(rect: CGRect(x: x - 0.1, y: y, width: 0.2, height: 0.2), facing: facing)], joints: joints), in: crop, horizon: horizon)
        }
        XCTAssertGreaterThan(rules(0.33, 0.2, facing: 1)["gaze"]!, 0.9)    // looks into the picture
        XCTAssertLessThan(rules(0.33, 0.2, facing: -1)["gaze"]!, -0.9)     // looks out of it
        XCTAssertGreaterThan(rules(0.5, 0.2)["headroom"]!, 0.5)
        XCTAssertLessThan(rules(0.5, 0.02)["headroom"]!, 0)
        XCTAssertGreaterThan(rules(0.5, 0.28)["eyes"]!, rules(0.5, 0.7)["eyes"]!)
        XCTAssertEqual(rules(0.5, 0.2, joints: [CGPoint(x: 0.5, y: 0.99), CGPoint(x: 0.6, y: 0.99)])["joints"], 1)
        XCTAssertEqual(rules(0.5, 0.2, joints: [CGPoint(x: 0.5, y: 0.8)])["joints"], 0)
        XCTAssertEqual(rules(0.5, 0.2, horizon: 0.3)["throughHead"], 1)
    }

    func testColorsBalanceAndContrast() {
        let size = CGRect(x: 0, y: 0, width: 200, height: 150), whole = CGRect(x: 0, y: 0, width: 1, height: 1)
        func with(_ color: CIColor, _ r: CGRect, over back: CIImage) -> CIImage { CIImage(color: color).cropped(to: r).composited(over: back) }
        let blue = CIImage(color: CIColor(red: 0.1, green: 0.4, blue: 0.9)).cropped(to: size)
        let box = CGRect(x: 20, y: 40, width: 50, height: 60), spot = CGRect(x: 0.1, y: 1 - 100 / 150.0, width: 0.25, height: 0.4)
        let orange = Pixels(with(CIColor(red: 1, green: 0.55, blue: 0.1), box, over: blue))
        XCTAssertGreaterThan(orange.layout(in: whole).harmony, 0.9)        // opposites
        XCTAssertLessThan(orange.layout(in: whole).balance, 0.1)           // everything is at the left
        XCTAssertGreaterThan(orange.contrast(of: spot), 0.9)
        XCTAssertLessThan(Pixels(blue).contrast(of: spot), 0.1)
        let mixed = Pixels(with(CIColor(red: 0.1, green: 0.8, blue: 0.1), CGRect(x: 100, y: 0, width: 50, height: 150), over: with(CIColor(red: 0.9, green: 0.1, blue: 0.3), CGRect(x: 0, y: 0, width: 70, height: 150), over: blue)))
        XCTAssertLessThan(mixed.layout(in: whole).harmony, 0.5)
    }

    func testOddGroupsAreNoticed() {
        let crop = CGRect(x: 0, y: 0, width: 400, height: 300)
        func dogs(_ n: Int) -> [BestShot.Subject] { (0..<n).map { BestShot.Subject(rect: CGRect(x: 20 + 60 * $0, y: 100, width: 40, height: 40), weight: 0.4, name: "dog") } }
        XCTAssertTrue(BestShot.isOddGroup(crop, in: dogs(3), lone: []))
        XCTAssertFalse(BestShot.isOddGroup(crop, in: dogs(4), lone: []))
        XCTAssertFalse(BestShot.isOddGroup(crop, in: dogs(1), lone: []))
        XCTAssertTrue(BestShot.isOddGroup(crop, in: [], lone: dogs(3).map(\.rect)))
    }

    func testTheEnhancedCopyIsAlwaysGraded() {
        XCTAssertNotEqual(Enhancer.best(for: gray, style: .original).look, .original)
        XCTAssertEqual(Enhancer.best(for: gray, style: .noir).look, .noir)
        XCTAssertNotEqual(Enhancer.best(for: gray, style: .original).look, .dusk, "a purple cast on grey")
    }

    func testATinyPlaneInThePlainSkyIsFound() throws {
        let sky = CIImage(color: CIColor(red: 0.3, green: 0.5, blue: 0.7)).cropped(to: CGRect(x: 0, y: 0, width: 600, height: 800))
        let plane = CIImage(color: .white).cropped(to: CGRect(x: 300, y: 400, width: 18, height: 10))
        let found = Pixels(plane.composited(over: sky), longSide: 400).loners()
        XCTAssertEqual(found.count, 1)
        let r = try XCTUnwrap(found.first)
        XCTAssertEqual(r.midX, 0.515, accuracy: 0.01)
        XCTAssertEqual(r.midY, 0.494, accuracy: 0.01)
        XCTAssertTrue(Pixels(sky, longSide: 400).loners().isEmpty)
        // The search tries framing it tightly, and tight details elsewhere.
        let whole = CGRect(x: 0, y: 0, width: 1, height: 1)
        XCTAssertTrue(BestShot.candidates(subjects: [r], in: whole, aspect: 0.75, minWidth: 0.05).contains { $0.contains(r) && $0.width < 0.1 })
        XCTAssertTrue(BestShot.candidates(subjects: [], in: whole, aspect: 0.75, minWidth: 0.05).contains { $0.width < 0.15 })
    }

    func testSpecsAndDateFrames() {
        let tags: [String: Any] = [
            kCGImagePropertyTIFFDictionary as String: [kCGImagePropertyTIFFModel as String: "iPhone 18 Pro"],
            kCGImagePropertyExifDictionary as String: [
                kCGImagePropertyExifFNumber as String: 1.78, kCGImagePropertyExifExposureTime as String: 1 / 120.0,
                kCGImagePropertyExifFocalLenIn35mmFilm as String: 24, kCGImagePropertyExifISOSpeedRatings as String: [100],
                kCGImagePropertyExifDateTimeOriginal as String: "2026:12:25 13:46:00"] as [String: Any],
        ]
        XCTAssertEqual(PhotoTags.camera(tags), "iPhone 18 Pro")
        XCTAssertEqual(PhotoTags.settings(tags), "24mm  f/1.8  1/120s  ISO 100")
        XCTAssertEqual(PhotoTags.day(tags), "12 25 '26")
        let photo = gray.settingProperties(tags)
        let specs = Renderer.render(photo, Edits(border: .specs))
        XCTAssertGreaterThan(specs.extent.height, 450)
        // The words darken the paper under the photo.
        let foot = specs.cropped(to: CGRect(x: 60, y: -40, width: 180, height: 36))
        XCTAssertTrue((150..<253).contains(average(foot)[0]), "\(average(foot))")
        let dated = Renderer.render(photo, Edits(border: .date))
        XCTAssertEqual(dated.extent, gray.extent)
        XCTAssertNotEqual(average(dated.cropped(to: CGRect(x: 200, y: 0, width: 100, height: 50))), average(gray))
    }

    func testTurningAwayResetsButSmallMovesDoNot() {
        func aim(_ degrees: Double) -> SIMD3<Double> { SIMD3(sin(degrees * .pi / 180), 0, cos(degrees * .pi / 180)) }
        XCTAssertFalse(Geometry.hasTurnedAway(from: aim(0), to: aim(10), zoom: 1))
        XCTAssertTrue(Geometry.hasTurnedAway(from: aim(0), to: aim(30), zoom: 1))
        XCTAssertTrue(Geometry.hasTurnedAway(from: aim(0), to: aim(10), zoom: 4))
        XCTAssertFalse(Geometry.hasTurnedAway(from: aim(0), to: aim(4), zoom: 10))
        XCTAssertFalse(Geometry.hasTurnedAway(from: aim(20), to: aim(20), zoom: 8))
    }

    func testATinyBackgroundFigureHardlyMattersWhenCut() {
        let area = CGRect(x: 0, y: 0, width: 900, height: 1200), crop = CGRect(x: 200, y: 200, width: 450, height: 600)
        func cut(_ height: CGFloat) -> Double {
            BestShot.composition(crop, subjects: [BestShot.Subject(rect: CGRect(x: 640, y: 400, width: 20, height: height), weight: 0.3, name: "person")], area: area)
        }
        XCTAssertLessThan(cut(300), cut(20))
        XCTAssertEqual(cut(20), BestShot.composition(crop, subjects: [], area: area), accuracy: 0.2)
    }

    private let lens = Lens(focal: 280, center: CGPoint(x: 195, y: 260), isFront: false)

    func testTheBoxStaysOnItsSpotWhenThePhoneTurns() throws {
        func after(_ rate: SIMD3<Double>, from p: CGPoint, front: Bool = false) throws -> CGPoint {
            var l = lens; l.isFront = front
            var f = Follower(l.direction(of: p))
            for _ in 0..<60 { f.turn(rate, for: 1.0 / 60) }
            return try XCTUnwrap(l.point(of: f.aim))
        }
        let ten = 10 * Double.pi / 180, far = 280 * tan(ten)
        // Axes: +y turns the phone's right side away from you, so the camera swings left; +x tips the camera up.
        let left = try after(SIMD3(0, ten, 0), from: lens.center)
        XCTAssertEqual(left.x, 195 + far, accuracy: 0.5); XCTAssertEqual(left.y, 260, accuracy: 0.5)
        let up = try after(SIMD3(ten, 0, 0), from: lens.center)
        XCTAssertEqual(up.x, 195, accuracy: 0.5); XCTAssertEqual(up.y, 260 + far, accuracy: 0.5)
        // Rolling the phone anticlockwise turns the picture clockwise.
        let rolled = try after(SIMD3(0, 0, .pi / 2), from: CGPoint(x: 195, y: 160))
        XCTAssertEqual(rolled.x, 295, accuracy: 0.5); XCTAssertEqual(rolled.y, 260, accuracy: 0.5)
        // The mirrored front camera: the same turn slides the picture the same way sideways, and the opposite way vertically.
        XCTAssertEqual(try after(SIMD3(0, ten, 0), from: lens.center, front: true).x, 195 - far, accuracy: 0.5)
        XCTAssertEqual(try after(SIMD3(ten, 0, 0), from: lens.center, front: true).y, 260 - far, accuracy: 0.5)
    }

    func testAStuckTrackerCannotHoldTheBox() throws {
        var f = Follower(lens.direction(of: lens.center))
        var rejected = false
        for i in 0..<60 {
            f.turn(SIMD3(0.3, 0, 0), for: 1.0 / 60)
            if i % 2 == 0, !rejected { rejected = !f.saw(lens.center, through: lens) }   // never moves on screen
        }
        XCTAssertTrue(rejected)
        XCTAssertEqual(try XCTUnwrap(lens.point(of: f.aim)).y, 260 + 280 * tan(0.3), accuracy: 1)
    }

    func testAGoodTrackerCorrectsTheBox() throws {
        var f = Follower(lens.direction(of: lens.center)), truth = lens.direction(of: CGPoint(x: 215, y: 260))
        for _ in 0..<90 {
            f.turn(SIMD3(0.2, 0, 0), for: 1.0 / 60); truth = turned(truth, by: SIMD3(0.2, 0, 0), for: 1.0 / 60)
            XCTAssertTrue(f.saw(try XCTUnwrap(lens.point(of: truth)), through: lens))
        }
        let box = try XCTUnwrap(lens.point(of: f.aim)), real = try XCTUnwrap(lens.point(of: truth))
        XCTAssertEqual(box.x, real.x, accuracy: 1); XCTAssertEqual(box.y, real.y, accuracy: 1)
    }

    func testTurnCatchesUpWithEverythingSinceTheScan() {
        var t = Turn(), f = Follower(SIMD3(0.2, -0.1, -1))
        for i in 0..<100 { let r = SIMD3(0.3, sin(Double(i)), -0.2); t.add(r, for: 0.016); f.turn(r, for: 0.016) }
        let gap = t.apply(SIMD3(0.2, -0.1, -1)) - f.aim
        XCTAssertEqual((gap * gap).sum(), 0, accuracy: 1e-12)
    }

    private func picture(_ parts: [(CGRect, CIColor)], on back: CIColor) -> Pixels {
        let all = CGRect(x: 0, y: 0, width: 150, height: 200)
        return Pixels(parts.reduce(CIImage(color: back).cropped(to: all)) { CIImage(color: $1.1).cropped(to: $1.0).composited(over: $0) })
    }

    func testDarkSidesMakeAFrameAndLightsGlow() {
        let whole = CGRect(x: 0, y: 0, width: 1, height: 1), dark = CIColor(red: 0.02, green: 0.02, blue: 0.03), sky = CIColor(red: 0.4, green: 0.6, blue: 0.9)
        let arch = picture([(CGRect(x: 35, y: 40, width: 80, height: 130), sky)], on: dark).light(in: whole)
        let open = picture([], on: sky).light(in: whole), black = picture([], on: dark).light(in: whole)
        XCTAssertGreaterThan(arch.frame, 0.8)
        XCTAssertEqual(open.frame, 0, accuracy: 0.01)
        XCTAssertGreaterThan(arch.score, open.score)
        XCTAssertLessThan(black.score, 0)
        let window = picture([(CGRect(x: 60, y: 90, width: 30, height: 20), CIColor(red: 1, green: 0.6, blue: 0.1))], on: dark).light(in: whole)
        XCTAssertGreaterThan(window.glow, 0.8)
        let paint = picture([(CGRect(x: 60, y: 90, width: 30, height: 20), CIColor(red: 1, green: 0.6, blue: 0.1))], on: sky).light(in: whole)
        XCTAssertEqual(paint.glow, 0, accuracy: 0.01)
    }

    func testMoveSuggestions() {
        func move(_ sees: String, _ main: String = "", pitch: Double = 0, backlit: Bool = false, big: Bool = false, far: Bool = false, lines: Bool = false, frame: Double = 0) -> String {
            BestShot.move(sees: sees, main: main, pitch: pitch, isBacklit: backlit, cannotFit: big, isFar: far, lines: lines, frame: frame)
        }
        XCTAssertEqual(move("Cat", "cat", pitch: -40), "Crouch to its eye level")
        XCTAssertEqual(move("Cat", "cat"), "")
        XCTAssertEqual(move("Person", "person", backlit: true), "Swap sides so light hits their face")
        XCTAssertEqual(move("Roof", big: true), "Step back to fit it all in")
        XCTAssertEqual(move("Lighthouse"), "Step back and frame it with a tree or arch")
        XCTAssertEqual(move("Lighthouse", frame: 0.9), "")
        XCTAssertEqual(move("Skyscraper"), "Get low and shoot up to make it look grand")
        XCTAssertEqual(move("Coffee", pitch: -60), "Hold the phone flat above it for a top-down shot")
        XCTAssertEqual(move("Coffee", pitch: -88), "")
    }

    func testATinyFigureShowsScale() {
        let crop = CGRect(x: 0, y: 0, width: 300, height: 400)
        func has(_ r: CGRect) -> Bool { BestShot.hasTinyFigure(crop, in: [BestShot.Subject(rect: r, weight: 0.2, name: "person")]) }
        XCTAssertTrue(has(CGRect(x: 150, y: 250, width: 10, height: 25)))
        XCTAssertFalse(has(CGRect(x: 100, y: 100, width: 90, height: 220)))
        XCTAssertFalse(has(CGRect(x: 2, y: 250, width: 10, height: 25)))
    }

    func testThumbsTurnTheTasteLearnedFromMarks() {
        XCTAssertEqual(Favourites.marks.count, 59)
        let average = Favourites.average, start = Taste().direction
        XCTAssertGreaterThan(start.map(abs).max() ?? 0, 0)
        // Something the marks say nothing about: thumbs up and down should pull it opposite ways.
        var look = average
        look[7] += 0.7
        func lean(_ taste: Taste) -> Double { Taste.lean(look, from: average, along: taste.direction) }
        let up = lean(Taste(ratings: [Taste.Rating(id: UUID(), liked: true, look: look)]))
        let down = lean(Taste(ratings: [Taste.Rating(id: UUID(), liked: false, look: look)]))
        XCTAssertGreaterThan(up, lean(Taste()))
        XCTAssertLessThan(down, lean(Taste()))
        XCTAssertLessThanOrEqual(abs(up), 0.3)
        XCTAssertEqual(Taste.lean([1, 2], from: average, along: start), 0)   // another kind of fingerprint
    }

    func testARejectedShotIsRecognised() {
        let taste = Taste(ratings: [Taste.Rating(id: UUID(), liked: false, look: [1, 0]), Taste.Rating(id: UUID(), liked: true, look: [0, 1])])
        XCTAssertEqual(taste.rejects([1, 0]), 1)
        XCTAssertEqual(taste.rejects([0.8, 0.6]), 0)
        XCTAssertEqual(taste.rejects([0, 1]), 0)
    }

    func testRatingsAreKeptChangedAndForgotten() {
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString), id = UUID()
        defer { try? FileManager.default.removeItem(at: file) }
        let store = TasteStore(file: file)
        store.add(Taste.Rating(id: id, liked: true, look: [1, 0]))
        XCTAssertEqual(TasteStore(file: file).liked(id), true)
        store.rate(id, gray, liked: false)
        XCTAssertEqual(TasteStore(file: file).liked(id), false)
        store.rate(id, gray, liked: nil)
        XCTAssertNil(TasteStore(file: file).liked(id))
        store.add(Taste.Rating(id: id, liked: true, look: [1, 0]))
        store.forget()
        XCTAssertTrue(TasteStore(file: file).taste.ratings.isEmpty)
    }

    func testTheBestOfThreeIsSharpWithOpenEyes() {
        XCTAssertEqual(BestFrame.choose(sharp: [5, 9, 6], faces: [0, 0, 0], eyes: [0, 0, 0]), 1)
        // A blink loses to a slightly softer photo.
        XCTAssertEqual(BestFrame.choose(sharp: [10, 8.5, 5], faces: [0.5, 0.5, 0.5], eyes: [0.08, 0.3, 0.3]), 1)
        XCTAssertEqual(BestFrame.choose(sharp: [7, 7, 7], faces: [0, 0, 0], eyes: [0, 0, 0]), 0)
        let checks = CIFilter(name: "CICheckerboardGenerator", parameters: ["inputWidth": 9])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 300, height: 400))
        let soft = checks.clampedToExtent().applyingGaussianBlur(sigma: 3).cropped(to: checks.extent)
        XCTAssertGreaterThan(BestFrame.sharpness(of: checks), 2 * BestFrame.sharpness(of: soft))
    }
}
