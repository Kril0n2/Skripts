import AVFoundation
import Photos
import SwiftUI
import UniformTypeIdentifiers
import Vision

struct Shot: Identifiable {
    let id = UUID()
    let image: CIImage
    var edits = Edits()
    var isSaved = false      // these exact edits are already in Photos
}

enum Ratio: String, CaseIterable, Identifiable {
    case classic = "3:4", portrait = "4:5", square = "1:1", tall = "9:16"
    var id: String { rawValue }
    var value: CGFloat {
        switch self { case .classic: 3 / 4; case .portrait: 4 / 5; case .square: 1; case .tall: 9 / 16 }
    }
}

/// `@Published` state is only touched on main, the session on `sessionQueue`, and tracking on `videoQueue`.
final class CameraModel: NSObject, ObservableObject {
    enum Access { case unknown, ready, denied, unavailable }
    enum Phase { case idle, scanning, sizing, guiding, framed }

    @Published var access = Access.unknown
    @Published var phase = Phase.idle
    @Published var hint = CameraModel.idleHint
    @Published var box: CGRect?              // in preview points
    @Published var shots: [BestShot.Result] = []   // what ✦ found, best first
    @Published var shotIndex = 0
    @Published var spotted: [BestShot.Spotted] = []   // what the scan can see, in preview points
    @Published var ratio = Ratio.classic
    @Published var flash = AVCaptureDevice.FlashMode.off
    @Published var timer = 0
    @Published var countdown: Int?
    @Published var zoom: CGFloat = 1         // as shown to the user: 0.5, 1, 2...
    @Published var presets: [CGFloat] = [0.5, 1, 2, 4, 8]
    @Published var style = Look.original     // .original means "choose for me"
    /// Keep the untouched original as an Apple ProRAW file.
    @Published var raw = UserDefaults.standard.object(forKey: "raw") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(raw, forKey: "raw")
            let on = raw
            sessionQueue.async { self.setRaw(on) }
        }
    }
    @Published var canRaw = false
    @Published var editing: Shot?
    @Published var last: Shot?
    @Published var thumbnail: UIImage? = UIImage(contentsOfFile: CameraModel.thumbnailURL.path)
    @Published var isCapturing = false
    @Published var isExposing = false        // still taking pictures, so hold still
    @Published var isPromising = false       // there's a good shot somewhere in view

    static let idleHint = "Tap ✦ to find the best shot"
    static let goodGlance = 1.02   // above eight plain rooms and streets, below half of the test photos worth taking
    static let sizingHint = "Size the frame. It locks when you let go."

    static let thumbnailURL = URL.cachesDirectory.appending(path: "last.jpg")

    let session = AVCaptureSession()
    let previewLayer = AVCaptureVideoPreviewLayer()
    let tilt = Tilt()
    var previewSize = CGSize.zero
    var findsShots = true
    var scansWide = true                     // zoom all the way out first, to see the most
    var takesThree = true                    // take three photos and keep the best
    var glances = true { didSet { if !glances { isPromising = false } } }   // look for good views while idle
    var opensPhoto = true                    // show each photo in the editor after taking it

    private let sessionQueue = DispatchQueue(label: "camera.session")
    private let videoQueue = DispatchQueue(label: "camera.video")
    private let scanQueue = DispatchQueue(label: "camera.scan", qos: .userInitiated)
    private let photoQueue = DispatchQueue(label: "camera.photo", qos: .userInitiated)
    private let photoOutput = AVCapturePhotoOutput()
    private let videoOutput = AVCaptureVideoDataOutput()

    // Main
    private var sourceSize = CGSize(width: 3, height: 4)
    private var zoomLimits: ClosedRange<CGFloat> = 0.5...20
    private var zoomBeforeFraming: CGFloat = 1
    private var alignedTime = 0.0
    private var awayTime = 0.0               // how long the shot has been out of view
    private var aim: SIMD3<Double>?          // where the camera pointed when the shot was framed
    private var awayCount = 0
    private var focalAtOne = 0.72            // focal length at 1x, as a share of the picture's long side
    private var turn = Turn()                // since the scanned picture was taken
    private var follower: Follower?
    private var marks: [(aim: SIMD3<Double>, size: CGSize, name: String)] = []   // where the spotted things are
    private var trackSize = CGSize.zero      // of the tracked subject, in preview points
    private var trackOffset = CGSize.zero    // from the tracked subject to the middle of the box
    private var trackID = 0                  // so late answers from an old track are ignored
    private var needsTrack = false
    private var scanCount = 0
    private var countdownTask: Task<Void, Never>?
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var rotationObserver: NSKeyValueObservation?
    private var zoomObserver: NSKeyValueObservation?
    private var position = AVCaptureDevice.Position.back
    private var pending: [Int64: (photo: Data?, raw: Data?)] = [:]
    private var burst: [(photo: Data?, raw: Data?)] = []
    private var burstLeft = 0, exposuresLeft = 0
    private var isGlancing = false, lastGlance = Date.distantPast

    // Session queue
    private var device: AVCaptureDevice?
    private var wantsRaw = UserDefaults.standard.object(forKey: "raw") as? Bool ?? true

    // Video queue
    private var trackRequest: VNTrackObjectRequest?
    private var trackHandler = VNSequenceRequestHandler()
    private var weakFrames = 0
    private var glance = false
    private var tracking = 0                 // the trackID being followed
    private var scan: Scan?
    private var scanID = 0
    private var lastSourceSize = CGSize.zero

    override init() {
        super.init()
        previewLayer.session = session
        previewLayer.videoGravity = .resizeAspectFill
        tilt.onMove = { [weak self] in self?.phoneMoved($0, for: $1, aim: $2) }
    }

    private struct Scan { let visible: CGRect, aspect: CGFloat, zoomRoom: CGFloat, pitch: Double?, taste: Taste }

    // MARK: Session

    func start() {
        tilt.start()
        #if targetEnvironment(simulator)
        access = .ready
        sourceSize = Demo.image.extent.size
        #else
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: startSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { ok in
                DispatchQueue.main.async { ok ? self.startSession() : (self.access = .denied) }
            }
        default: access = .denied
        }
        #endif
    }

    func stop() {
        tilt.stop()
        cancelCountdown()
        sessionQueue.async { if self.session.isRunning { self.session.stopRunning() } }
    }

    private func startSession() {
        let position = position
        sessionQueue.async {
            if self.device == nil { self.configure(position) }
            if self.device != nil, !self.session.isRunning { self.session.startRunning() }
        }
    }

    func flip() {
        cancelFraming()
        position = position == .back ? .front : .back
        let position = position
        sessionQueue.async { self.configure(position) }
    }

    private func configure(_ position: AVCaptureDevice.Position) {
        let types: [AVCaptureDevice.DeviceType] = position == .back
            ? [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera]
            : [.builtInTrueDepthCamera, .builtInWideAngleCamera]
        // The discovery session returns devices in the order of `types`.
        let found = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: position).devices.first
        guard let camera = found, let input = try? AVCaptureDeviceInput(device: camera) else {
            DispatchQueue.main.async { self.access = .unavailable }
            return
        }

        session.beginConfiguration()
        session.sessionPreset = .photo
        session.inputs.forEach(session.removeInput)
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            DispatchQueue.main.async { self.access = .unavailable }
            return
        }
        session.addInput(input)
        if session.outputs.isEmpty {
            videoOutput.alwaysDiscardsLateVideoFrames = true
            // Full-size frames, not screen-size ones: the scan looks for small, far-off things.
            videoOutput.automaticallyConfiguresOutputBufferDimensions = false
            videoOutput.deliversPreviewSizedOutputBuffers = false
            videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
            if session.canAddOutput(videoOutput) { session.addOutput(videoOutput) }
            if session.canAddOutput(photoOutput) { session.addOutput(photoOutput) }
            photoOutput.maxPhotoQualityPrioritization = .quality
        }
        if let c = videoOutput.connection(with: .video), c.isVideoMirroringSupported {
            c.automaticallyAdjustsVideoMirroring = false
            c.isVideoMirrored = position == .front
        }
        photoOutput.isAppleProRAWEnabled = wantsRaw && photoOutput.isAppleProRAWSupported
        session.commitConfiguration()
        device = camera
        let format = camera.activeFormat
        let view = Double(camera.isGeometricDistortionCorrectionEnabled ? format.geometricDistortionCorrectedVideoFieldOfView : format.videoFieldOfView)
        let focal = view > 1 ? 0.5 / tan(view * .pi / 360) / Double(camera.displayVideoZoomFactorMultiplier) : 0.72
        let canRaw = photoOutput.isAppleProRAWSupported

        let factor = camera.displayVideoZoomFactorMultiplier
        let low = camera.minAvailableVideoZoomFactor * factor
        let high = max(low, min(camera.maxAvailableVideoZoomFactor * factor, 20))
        setZoom(1, animated: false)

        DispatchQueue.main.async {
            self.access = .ready
            self.canRaw = canRaw
            self.focalAtOne = focal
            self.zoomLimits = low...high
            self.presets = [0.5, 1, 2, 4, 8].filter { $0 >= low - 0.05 && $0 <= high }
            self.zoomObserver = camera.observe(\.videoZoomFactor, options: [.initial, .new]) { [weak self] d, _ in
                let shown = d.videoZoomFactor * d.displayVideoZoomFactorMultiplier
                DispatchQueue.main.async { self?.zoom = shown }
            }
            let rotation = AVCaptureDevice.RotationCoordinator(device: camera, previewLayer: self.previewLayer)
            self.rotation = rotation
            self.rotationObserver = rotation.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.initial, .new]) { [weak self] r, _ in
                let angle = r.videoRotationAngleForHorizonLevelPreview
                DispatchQueue.main.async { self?.rotatePreview(angle) }
            }
        }
    }

    private func setRaw(_ on: Bool) {
        wantsRaw = on
        guard device != nil, photoOutput.isAppleProRAWSupported else { return }
        session.beginConfiguration()
        photoOutput.isAppleProRAWEnabled = on
        session.commitConfiguration()
    }

    private func rotatePreview(_ angle: CGFloat) {
        for c in [previewLayer.connection, videoOutput.connection(with: .video)] {
            if let c, c.isVideoRotationAngleSupported(angle) { c.videoRotationAngle = angle }
        }
    }

    private func withDevice(_ change: @escaping (AVCaptureDevice) -> Void) {
        sessionQueue.async {
            guard let d = self.device, (try? d.lockForConfiguration()) != nil else { return }
            change(d)
            d.unlockForConfiguration()
        }
    }

    // MARK: Zoom and focus

    func setZoom(_ shown: CGFloat, animated: Bool) {
        #if targetEnvironment(simulator)
        DispatchQueue.main.async { withAnimation(animated ? .easeInOut(duration: 0.8) : nil) { self.zoom = shown } }
        #else
        withDevice { d in
            let raw = shown / d.displayVideoZoomFactorMultiplier
            let target = min(max(raw, d.minAvailableVideoZoomFactor), d.maxAvailableVideoZoomFactor)
            if animated {
                let doublings = abs(log2(target / d.videoZoomFactor))
                d.ramp(toVideoZoomFactor: target, withRate: Float(max(doublings / 0.9, 2)))
            } else {
                d.cancelVideoZoomRamp()
                d.videoZoomFactor = target
            }
        }
        #endif
    }

    func pinch(to shown: CGFloat) {
        guard phase == .idle || phase == .framed else { return }
        setZoom(min(max(shown, zoomLimits.lowerBound), zoomLimits.upperBound), animated: false)
    }

    func focus(at point: CGPoint) {
        let p = previewLayer.captureDevicePointConverted(fromLayerPoint: point)
        withDevice { d in
            if d.isFocusPointOfInterestSupported { d.focusPointOfInterest = p; d.focusMode = .continuousAutoFocus }
            if d.isExposurePointOfInterestSupported { d.exposurePointOfInterest = p; d.exposureMode = .continuousAutoExposure }
        }
    }

    // MARK: Framing

    /// The ✦ button: look for the best shot, or let the user draw one if that's switched off.
    func beginFraming() {
        if phase != .framed { zoomBeforeFraming = zoom }
        let startZoom = scansWide && findsShots ? min(zoomLimits.lowerBound, zoomBeforeFraming) : zoomBeforeFraming
        let zoomingOut = abs(startZoom - zoom) > 0.01
        if zoomingOut { setZoom(startZoom, animated: true) }
        box = nil
        clearMarks()
        shots = []
        stopTracking()
        guard findsShots, previewSize.width > 0 else { beginSizing(); return }
        phase = .scanning
        isPromising = false
        turn = Turn()
        scanCount += 1
        hint = "Scanning the scene… hold steady"
        let scan = Scan(
            visible: Geometry.normalizedRect(view: CGRect(origin: .zero, size: previewSize), source: sourceSize, view: previewSize),
            aspect: ratio.value, zoomRoom: zoomLimits.upperBound / startZoom,
            pitch: tilt.pitch.map { position == .front ? -$0 : $0 }, taste: TasteStore.shared.taste)
        // Let a zoom-out finish before looking.
        videoQueue.asyncAfter(deadline: .now() + (zoomingOut ? 1.2 : 0.1)) {
            #if targetEnvironment(simulator)
            let result = BestShot.find(in: Demo.image, visible: scan.visible, aspect: scan.aspect, zoomRoom: scan.zoomRoom, pitch: scan.pitch, taste: scan.taste, progress: self.report, spotted: self.show)
            DispatchQueue.main.async { self.found(result) }
            #else
            self.scan = scan
            #endif
        }
    }

    /// Marks what the scan found for a moment, while it compares shots.
    private func show(_ things: [BestShot.Spotted]) {
        DispatchQueue.main.async {
            guard self.phase == .scanning, !things.isEmpty else { return }
            let lens = self.lens
            self.marks = things.map {
                let r = Geometry.viewRect(normalized: $0.rect, source: self.sourceSize, view: self.previewSize)
                return (lens.direction(of: CGPoint(x: r.midX, y: r.midY)), r.size, $0.name)
            }
            self.placeMarks()
            let count = self.scanCount
            self.hint = "Found \(things.count) \(things.count == 1 ? "subject" : "subjects")… hold steady"
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { if count == self.scanCount { self.clearMarks() } }
        }
    }

    private func clearMarks() { marks = []; spotted = [] }

    private func placeMarks() {
        let lens = lens
        spotted = marks.compactMap { m in
            lens.point(of: turn.apply(m.aim)).map {
                BestShot.Spotted(rect: CGRect(x: $0.x - m.size.width / 2, y: $0.y - m.size.height / 2, width: m.size.width, height: m.size.height), name: m.name)
            }
        }
    }

    /// The preview as it is now.
    private var lens: Lens {
        let picture = Geometry.viewRect(normalized: CGRect(x: 0, y: 0, width: 1, height: 1), source: sourceSize, view: previewSize)
        return Lens(focal: focalAtOne * Double(max(zoom, 0.1)) * Double(max(picture.width, picture.height, 1)),
                    center: CGPoint(x: previewSize.width / 2, y: previewSize.height / 2), isFront: position == .front)
    }

    /// Says what the search is doing right now.
    private func report(_ step: String) {
        DispatchQueue.main.async { if self.phase == .scanning, self.spotted.isEmpty { self.hint = step + " hold steady" } }
    }

    /// Drawing a box by hand also replaces a found shot.
    func beginSizing() {
        stopTracking()
        shots = []
        box = nil
        phase = .sizing
        hint = Self.sizingHint
    }

    private func found(_ results: [BestShot.Result]) {
        guard phase == .scanning else { stopTracking(); return }
        guard !results.isEmpty else {
            beginSizing()
            hint = "Nothing stood out. Drag a box around what you want."
            return
        }
        shots = results
        show(0)
    }

    /// Swaps to the next shot from the same scan.
    func nextShot() {
        guard phase == .guiding, shots.count > 1 else { return }
        show((shotIndex + 1) % shots.count)
    }

    /// A thumb on the shot in the frame. Thumbs down swaps it for the next one right away; either way the next scan knows.
    func rate(liked: Bool) {
        guard phase == .guiding || phase == .framed, shots.indices.contains(shotIndex) else { return }
        let shot = shots[shotIndex], store = TasteStore.shared
        if liked, store.liked(shot.id) == true { return store.remove(shot.id) }
        store.add(Taste.Rating(id: shot.id, liked: liked, look: shot.look))
        guard !liked else { return }
        shots.remove(at: shotIndex)
        if phase == .guiding, !shots.isEmpty { show(shotIndex % shots.count) } else { endFraming(hint: "Got it. Tap ✦ for something else.") }
    }

    private func show(_ index: Int) {
        shotIndex = index
        let result = shots[index]
        let crop = Geometry.viewRect(normalized: result.crop, source: sourceSize, view: previewSize)
        let anchor = Geometry.viewRect(normalized: result.anchor, source: sourceSize, view: previewSize)
        guide(to: crop, tracking: anchor)
    }

    /// Both rects are where things were in the scanned picture; the phone may have turned since.
    private func guide(to crop: CGRect, tracking anchor: CGRect) {
        let aim = turn.apply(lens.direction(of: CGPoint(x: crop.midX, y: crop.midY)))
        follower = Follower(aim)
        let middle = lens.point(of: aim) ?? CGPoint(x: crop.midX, y: crop.midY)
        let slide = CGSize(width: middle.x - crop.midX, height: middle.y - crop.midY)
        let crop = crop.offsetBy(dx: slide.width, dy: slide.height), anchor = anchor.offsetBy(dx: slide.width, dy: slide.height)
        box = crop
        trackSize = anchor.size
        trackOffset = CGSize(width: crop.midX - anchor.midX, height: crop.midY - anchor.midY)
        alignedTime = 0
        awayTime = 0
        trackID += 1
        needsTrack = true
        clearMarks()
        phase = .guiding
        hint = Geometry.direction(center: CGPoint(x: crop.midX, y: crop.midY), box: crop.size, view: previewSize)
        #if !targetEnvironment(simulator)
        focus(at: CGPoint(x: anchor.midX, y: anchor.midY))
        #endif
    }

    func cancelFraming() {
        endFraming(hint: Self.idleHint)
    }

    private func endFraming(hint: String) {
        if phase != .idle, abs(zoom - zoomBeforeFraming) > 0.01 { setZoom(zoomBeforeFraming, animated: true) }
        clearMarks()
        phase = .idle
        box = nil
        follower = nil
        self.hint = hint
        stopTracking()
    }

    private func stopTracking() {
        trackID += 1
        needsTrack = false
        videoQueue.async { self.trackRequest = nil; self.scan = nil; self.scanID += 1 }
    }

    /// Follows the hand-drawn box until it reaches the middle of the frame.
    func lock() {
        guard phase == .sizing, let box, previewSize.width > 0 else { return }
        turn = Turn()
        guide(to: box, tracking: box)
    }

    /// Every gyroscope reading: keeps the box and the labels on their spots as the phone turns.
    private func phoneMoved(_ rate: SIMD3<Double>, for time: Double, aim: SIMD3<Double>) {
        let speed = (rate * rate).sum().squareRoot()
        turn.add(rate, for: time)
        if phase == .scanning, !marks.isEmpty { placeMarks() }
        if phase == .guiding {
            follower?.turn(rate, for: time)
            placeBox(speed: speed, time: time)
        }
        pointed(aim)
        // The view has changed, so what was seen no longer counts.
        if isPromising, speed > 1.5 || phase != .idle { isPromising = false }
        if phase == .idle, glances, !isGlancing, speed < 0.5, Date().timeIntervalSince(lastGlance) > 1.2, !isCapturing, editing == nil { takeGlance() }
    }

    /// Checks one frame for a good shot, unless the phone is hot or saving power.
    private func takeGlance() {
        let info = ProcessInfo.processInfo
        lastGlance = Date()
        guard !info.isLowPowerModeEnabled, info.thermalState == .nominal || info.thermalState == .fair else { isPromising = false; return }
        isGlancing = true
        videoQueue.async { self.glance = true }
    }

    private func glanced(_ score: Double) {
        isGlancing = false
        lastGlance = Date()
        // Harder to turn on than to keep on, so it doesn't flicker.
        isPromising = phase == .idle && glances && score > (isPromising ? Self.goodGlance - 0.15 : Self.goodGlance)
    }

    private func placeBox(speed: Double, time: Double) {
        guard let follower, let old = box else { return }
        let view = CGRect(origin: .zero, size: previewSize)
        let middle = lens.point(of: follower.aim)
        if let middle {
            // The size is the framing that was chosen, so only the position changes.
            box = CGRect(x: middle.x - old.width / 2, y: middle.y - old.height / 2, width: old.width, height: old.height)
        }
        guard let middle, let box, box.intersects(view) else {
            awayTime += time
            if awayTime > 1.5 { endFraming(hint: "You moved away from it. Tap ✦ to scan again.") }
            return
        }
        awayTime = 0
        let next = Geometry.direction(center: middle, box: box.size, view: previewSize)
        if next != hint { hint = next }
        // Zoom once it's centred and the phone has nearly stopped, not while sweeping past.
        alignedTime = speed < 0.5 && Geometry.isAligned(center: middle, box: box.size, view: previewSize) ? alignedTime + time : 0
        if alignedTime > 0.2 { zoomIn(on: box.size); return }

        let subject = CGRect(x: middle.x - trackOffset.width - trackSize.width / 2, y: middle.y - trackOffset.height - trackSize.height / 2,
                             width: trackSize.width, height: trackSize.height)
        // Start image tracking from a steady view of the whole subject.
        if needsTrack, speed < 0.25, view.insetBy(dx: -2, dy: -2).contains(subject) {
            needsTrack = false
            trackID += 1
            let id = trackID, seed = Geometry.normalizedRect(view: subject, source: sourceSize, view: previewSize)
            videoQueue.async { self.startTracking(seed, id: id) }
        }
    }

    private func subjectSeen(at normalized: CGRect, id: Int) {
        guard phase == .guiding, id == trackID, !needsTrack else { return }
        let r = Geometry.viewRect(normalized: normalized, source: sourceSize, view: previewSize)
        let middle = CGPoint(x: r.midX + trackOffset.width, y: r.midY + trackOffset.height)
        if follower?.saw(middle, through: lens) == false { trackLost(id: id) }
    }

    /// The gyroscope still has the box, so just look for the subject again.
    private func trackLost(id: Int) {
        guard phase == .guiding, id == trackID else { return }
        trackID += 1
        needsTrack = true
        videoQueue.async { self.trackRequest = nil }
    }

    /// Moving away from a framed shot puts the camera back to how it was before ✦.
    private func pointed(_ direction: SIMD3<Double>) {
        guard phase == .framed, editing == nil, !isCapturing, countdown == nil else { awayCount = 0; return }
        guard let aim else { self.aim = direction; return }
        awayCount = Geometry.hasTurnedAway(from: aim, to: direction, zoom: zoom) ? awayCount + 1 : 0
        // Half a second, so a bump doesn't lose the shot.
        if awayCount >= 28 { cancelFraming() }
    }

    private func zoomIn(on size: CGSize) {
        aim = nil
        awayCount = 0
        stopTracking()
        phase = .framed
        box = nil
        hint = shots.indices.contains(shotIndex) ? shots[shotIndex].tip : "Framed. Take the shot."
        setZoom(Geometry.targetZoom(current: zoom, box: size, view: previewSize, max: zoomLimits.upperBound), animated: true)
    }

    #if targetEnvironment(simulator)
    func demoFramed() { if let box { zoomIn(on: box.size) } }
    #endif

    // MARK: Capture

    func shutter() {
        if countdownTask != nil { cancelCountdown(); return }
        guard timer > 0 else { capture(); return }
        countdownTask = Task { @MainActor in
            for n in stride(from: timer, to: 0, by: -1) {
                countdown = n
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
            }
            cancelCountdown()
            capture()
        }
    }

    private func cancelCountdown() {
        countdownTask?.cancel()
        countdownTask = nil
        countdown = nil
    }

    private func capture() {
        guard access == .ready, !isCapturing else { return }
        #if targetEnvironment(simulator)
        let data = Renderer.context.jpegRepresentation(of: Demo.image, colorSpace: Renderer.colorSpace)
        photoQueue.async { self.process(data, raw: nil) }
        #else
        isCapturing = true
        isExposing = true
        // Three flashes in a row would annoy everyone.
        let count = takesThree && flash == .off ? 3 : 1
        burst = []
        burstLeft = count
        exposuresLeft = count
        let angle = rotation?.videoRotationAngleForHorizonLevelCapture ?? 90
        let flash = flash
        sessionQueue.async {
            guard self.session.isRunning, let c = self.photoOutput.connection(with: .video) else {
                DispatchQueue.main.async { self.isCapturing = false; self.isExposing = false }
                return
            }
            if c.isVideoRotationAngleSupported(angle) { c.videoRotationAngle = angle }
            // ProRAW comes with a normal photo alongside, which the enhanced copy is made from.
            let proRAW = self.wantsRaw ? self.photoOutput.availableRawPhotoPixelFormatTypes.first(where: AVCapturePhotoOutput.isAppleProRAWPixelFormat) : nil
            let codec: AVVideoCodecType = self.photoOutput.availablePhotoCodecTypes.contains(.hevc) ? .hevc : .jpeg
            for _ in 0..<count {
                let settings = proRAW.map { AVCapturePhotoSettings(rawPixelFormatType: $0, processedFormat: [AVVideoCodecKey: codec]) }
                    ?? AVCapturePhotoSettings()
                settings.photoQualityPrioritization = .quality
                if self.photoOutput.supportedFlashModes.contains(flash) { settings.flashMode = flash }
                self.photoOutput.capturePhoto(with: settings, delegate: self)
            }
        }
        #endif
    }

    /// Runs on `photoQueue`: saves the untouched photo and an enhanced copy.
    private func process(_ data: Data?, raw: Data?, of count: Int = 1) {
        guard let data, let whole = Renderer.load(data) else {
            DispatchQueue.main.async { self.finish(nil, hint: "That photo failed. Try again.") }
            return
        }
        let (ratio, style) = DispatchQueue.main.sync { (self.ratio, self.style) }
        let image = Renderer.crop(whole, portraitAspect: ratio.value)
        // Uncropped photos keep the camera's own file, byte for byte.
        let isWhole = abs(image.extent.width - whole.extent.width) < 8 && abs(image.extent.height - whole.extent.height) < 8
        let original = raw != nil ? nil : isWhole ? data : Renderer.encode(image, Edits())
        let edits = Enhancer.best(for: image, style: style)
        let thumb = Renderer.cgImage(Renderer.render(Renderer.thumbnail(image, longSide: 260), edits)).map { UIImage(cgImage: $0) }
        try? thumb?.jpegData(compressionQuality: 0.8)?.write(to: Self.thumbnailURL)
        let enhanced = Renderer.encode(image, edits)
        Task { @MainActor in
            self.thumbnail = thumb
            var shot = Shot(image: image, edits: edits)
            guard let enhanced, original != nil || raw != nil else {
                self.finish(shot, hint: "That photo couldn't be processed.")
                return
            }
            do {
                try await PhotoSaver.save([original, enhanced].compactMap { $0 }, raw: raw)
                shot.isSaved = true
                self.finish(shot, hint: (raw == nil ? "Saved the original and an enhanced copy" : "Saved the RAW and an enhanced copy") + (count > 1 ? ", best of \(count)" : ""))
            } catch { self.finish(shot, hint: error.localizedDescription) }
        }
    }

    private func finish(_ shot: Shot?, hint: String) {
        self.hint = hint
        if let shot { last = shot }
        guard opensPhoto || shot == nil else { return }
        isCapturing = false
        if let shot { editing = shot }
    }
}

enum PhotoSaver {
    struct NoAccess: LocalizedError {
        var errorDescription: String? { "Not saved: allow Photos in Settings > Shotline." }
    }

    static func save(_ files: [Data], raw: Data? = nil) async throws {
        let access = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard access == .authorized || access == .limited else { throw NoAccess() }
        try await PHPhotoLibrary.shared().performChanges {
            if let raw {
                let options = PHAssetResourceCreationOptions()
                options.uniformTypeIdentifier = UTType.dng.identifier
                PHAssetCreationRequest.forAsset().addResource(with: .photo, data: raw, options: options)
            }
            for data in files { PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil) }
        }
    }
}

extension CameraModel: AVCapturePhotoCaptureDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        guard error == nil, let data = photo.fileDataRepresentation() else { return }
        let id = photo.resolvedSettings.uniqueID, isRaw = photo.isRawPhoto
        DispatchQueue.main.async {
            if isRaw { self.pending[id, default: (nil, nil)].raw = data } else { self.pending[id, default: (nil, nil)].photo = data }
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        DispatchQueue.main.async {
            self.exposuresLeft -= 1
            if self.exposuresLeft <= 0 { self.isExposing = false }
        }
    }

    /// Comes last, once the RAW file and the normal photo have both arrived.
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor settings: AVCaptureResolvedPhotoSettings, error: Error?) {
        let id = settings.uniqueID
        DispatchQueue.main.async {
            if let files = self.pending.removeValue(forKey: id), files.photo != nil { self.burst.append(files) }
            self.burstLeft -= 1
            guard self.burstLeft <= 0 else { return }
            self.isExposing = false
            let taken = self.burst
            self.burst = []
            // With the editor about to open, the camera waits; otherwise it's free for the next photo.
            if !self.opensPhoto { self.isCapturing = false }
            self.photoQueue.async {
                guard !taken.isEmpty else { self.process(nil, raw: nil); return }
                let best = taken[BestFrame.pick(taken.compactMap(\.photo))]
                self.process(best.photo, raw: best.raw, of: taken.count)
            }
        }
    }
}

extension CameraModel: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let frame = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let size = CGSize(width: CVPixelBufferGetWidth(frame), height: CVPixelBufferGetHeight(frame))
        if size != lastSourceSize {
            lastSourceSize = size
            DispatchQueue.main.async { self.sourceSize = size }
        }
        if glance {
            glance = false
            let small = Renderer.thumbnail(CIImage(cvPixelBuffer: frame), longSide: 640)
            scanQueue.async {
                let score = BestShot.glance(at: small)
                DispatchQueue.main.async { self.glanced(score) }
            }
        }
        if let scan {
            self.scan = nil
            // Search a copy on its own queue, so the camera never has to wait for it.
            let still = Renderer.thumbnail(CIImage(cvPixelBuffer: frame), longSide: 3200)
            let id = scanID
            DispatchQueue.main.async { self.turn = Turn() }
            scanQueue.async {
                let shots = BestShot.find(in: still, visible: scan.visible, aspect: scan.aspect, zoomRoom: scan.zoomRoom, pitch: scan.pitch, taste: scan.taste, progress: self.report, spotted: self.show)
                self.videoQueue.async { if id == self.scanID { DispatchQueue.main.async { self.found(shots) } } }
            }
        }
        if let request = trackRequest { track(request, in: frame) }
    }

    private func startTracking(_ normalized: CGRect, id: Int) {
        tracking = id
        let seed = Geometry.flipped(normalized).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !seed.isNull, seed.width > 0.005, seed.height > 0.005 else { loseTrack(); return }
        weakFrames = 0
        trackHandler = VNSequenceRequestHandler()
        let request = VNTrackObjectRequest(detectedObjectObservation: VNDetectedObjectObservation(boundingBox: seed))
        request.trackingLevel = .accurate
        trackRequest = request
    }

    private func track(_ request: VNTrackObjectRequest, in frame: CVPixelBuffer) {
        try? trackHandler.perform([request], on: frame)
        if let seen = request.results?.first as? VNDetectedObjectObservation, seen.confidence > 0.5 {
            weakFrames = 0
            request.inputObservation = seen
            let r = Geometry.flipped(seen.boundingBox)
            let id = tracking
            DispatchQueue.main.async { self.subjectSeen(at: r, id: id) }
        } else {
            weakFrames += 1
            guard weakFrames > 15 else { return }
            loseTrack()
        }
    }

    private func loseTrack() {
        trackRequest = nil
        let id = tracking
        DispatchQueue.main.async { self.trackLost(id: id) }
    }
}
