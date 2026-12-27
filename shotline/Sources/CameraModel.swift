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

    static let idleHint = "Tap ✦ to find the best shot"
    static let sizingHint = "Size the frame. It locks when you let go."

    static let thumbnailURL = URL.cachesDirectory.appending(path: "last.jpg")

    let session = AVCaptureSession()
    let previewLayer = AVCaptureVideoPreviewLayer()
    let tilt = Tilt()
    var previewSize = CGSize.zero
    var findsShots = true
    var scansWide = true                     // zoom all the way out first, to see the most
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
    private var alignedFrames = 0
    private var aim: SIMD3<Double>?          // where the camera pointed when the shot was framed
    private var awayCount = 0
    private var tracked = CGRect.zero        // normalized
    private var trackOffset = CGSize.zero    // from the tracked subject to the middle of the box
    private var countdownTask: Task<Void, Never>?
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var rotationObserver: NSKeyValueObservation?
    private var zoomObserver: NSKeyValueObservation?
    private var position = AVCaptureDevice.Position.back
    private var pending: [Int64: (photo: Data?, raw: Data?)] = [:]

    // Session queue
    private var device: AVCaptureDevice?
    private var wantsRaw = UserDefaults.standard.object(forKey: "raw") as? Bool ?? true

    // Video queue
    private var trackRequest: VNTrackObjectRequest?
    private var trackHandler = VNSequenceRequestHandler()
    private var weakFrames = 0
    private var scan: Scan?
    private var scanned: (frame: CIImage, shots: [BestShot.Result])?
    private var scanID = 0
    private var lastSourceSize = CGSize.zero

    override init() {
        super.init()
        previewLayer.session = session
        previewLayer.videoGravity = .resizeAspectFill
        tilt.onAim = { [weak self] in self?.pointed($0) }
    }

    private struct Scan { let visible: CGRect, aspect: CGFloat, zoomRoom: CGFloat }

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
        let canRaw = photoOutput.isAppleProRAWSupported

        let factor = camera.displayVideoZoomFactorMultiplier
        let low = camera.minAvailableVideoZoomFactor * factor
        let high = max(low, min(camera.maxAvailableVideoZoomFactor * factor, 20))
        setZoom(1, animated: false)

        DispatchQueue.main.async {
            self.access = .ready
            self.canRaw = canRaw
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
        spotted = []
        shots = []
        stopTracking()
        guard findsShots, previewSize.width > 0 else { beginSizing(); return }
        phase = .scanning
        hint = "Scanning the scene… hold steady"
        let scan = Scan(
            visible: Geometry.normalizedRect(view: CGRect(origin: .zero, size: previewSize), source: sourceSize, view: previewSize),
            aspect: ratio.value, zoomRoom: zoomLimits.upperBound / startZoom)
        // Let a zoom-out finish before looking.
        videoQueue.asyncAfter(deadline: .now() + (zoomingOut ? 1.2 : 0.1)) {
            #if targetEnvironment(simulator)
            let result = BestShot.find(in: Demo.image, visible: scan.visible, aspect: scan.aspect, zoomRoom: scan.zoomRoom, progress: self.report, spotted: self.show)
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
            self.spotted = things.map {
                BestShot.Spotted(rect: Geometry.viewRect(normalized: $0.rect, source: self.sourceSize, view: self.previewSize), name: $0.name)
            }
            self.hint = "Found \(things.count) \(things.count == 1 ? "subject" : "subjects")… hold steady"
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.spotted = [] }
        }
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
        // Slide every shot by however far the current one has moved since it was found.
        let was = shots[shotIndex].anchor
        shots = shots.map { $0.moved(by: CGSize(width: tracked.midX - was.midX, height: tracked.midY - was.midY)) }
        show((shotIndex + 1) % shots.count)
        let anchor = shots[shotIndex].anchor
        videoQueue.async { self.startTracking(anchor) }
    }

    private func show(_ index: Int) {
        shotIndex = index
        let result = shots[index]
        tracked = result.anchor
        let crop = Geometry.viewRect(normalized: result.crop, source: sourceSize, view: previewSize)
        let anchor = Geometry.viewRect(normalized: result.anchor, source: sourceSize, view: previewSize)
        guide(to: crop, tracking: anchor)
    }

    private func guide(to crop: CGRect, tracking anchor: CGRect) {
        box = crop
        trackOffset = CGSize(width: crop.midX - anchor.midX, height: crop.midY - anchor.midY)
        alignedFrames = 0
        spotted = []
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
        spotted = []
        phase = .idle
        box = nil
        self.hint = hint
        stopTracking()
    }

    private func stopTracking() {
        videoQueue.async { self.trackRequest = nil; self.scan = nil; self.scanned = nil; self.scanID += 1 }
    }

    /// Follows the hand-drawn box until it reaches the middle of the frame.
    func lock() {
        guard phase == .sizing, let box, previewSize.width > 0 else { return }
        guide(to: box, tracking: box)
        let seed = Geometry.normalizedRect(view: box, source: sourceSize, view: previewSize)
        videoQueue.async { self.startTracking(seed) }
    }

    private func subjectMoved(to normalized: CGRect) {
        guard phase == .guiding, let old = box else { return }
        tracked = normalized
        let r = Geometry.viewRect(normalized: normalized, source: sourceSize, view: previewSize)
        // Follow the position only: the size is the framing the user chose.
        let now = CGRect(x: r.midX + trackOffset.width - old.width / 2, y: r.midY + trackOffset.height - old.height / 2, width: old.width, height: old.height)
        box = now
        let aligned = Geometry.isAligned(center: CGPoint(x: now.midX, y: now.midY), box: now.size, view: previewSize)
        alignedFrames = aligned ? alignedFrames + 1 : 0
        let next = Geometry.direction(center: CGPoint(x: now.midX, y: now.midY), box: now.size, view: previewSize)
        if next != hint { hint = next }
        if alignedFrames >= 4 { zoomIn(on: now.size) }
    }

    /// Moving away from a framed shot puts the camera back to how it was before ✦.
    private func pointed(_ direction: SIMD3<Double>) {
        guard phase == .framed, editing == nil, !isCapturing, countdown == nil else { awayCount = 0; return }
        guard let aim else { self.aim = direction; return }
        awayCount = Geometry.hasTurnedAway(from: aim, to: direction, zoom: zoom) ? awayCount + 1 : 0
        // Half a second, so a bump doesn't lose the shot.
        if awayCount >= 7 { cancelFraming() }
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
        let angle = rotation?.videoRotationAngleForHorizonLevelCapture ?? 90
        let flash = flash
        sessionQueue.async {
            guard self.session.isRunning, let c = self.photoOutput.connection(with: .video) else {
                DispatchQueue.main.async { self.isCapturing = false }
                return
            }
            if c.isVideoRotationAngleSupported(angle) { c.videoRotationAngle = angle }
            // ProRAW comes with a normal photo alongside, which the enhanced copy is made from.
            let proRAW = self.wantsRaw ? self.photoOutput.availableRawPhotoPixelFormatTypes.first(where: AVCapturePhotoOutput.isAppleProRAWPixelFormat) : nil
            let codec: AVVideoCodecType = self.photoOutput.availablePhotoCodecTypes.contains(.hevc) ? .hevc : .jpeg
            let settings = proRAW.map { AVCapturePhotoSettings(rawPixelFormatType: $0, processedFormat: [AVVideoCodecKey: codec]) }
                ?? AVCapturePhotoSettings()
            settings.photoQualityPrioritization = .quality
            if self.photoOutput.supportedFlashModes.contains(flash) { settings.flashMode = flash }
            self.photoOutput.capturePhoto(with: settings, delegate: self)
        }
        #endif
    }

    /// Runs on `photoQueue`: saves the untouched photo and an enhanced copy.
    private func process(_ data: Data?, raw: Data?) {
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
                self.finish(shot, hint: raw == nil ? "Saved the original and an enhanced copy" : "Saved the RAW and an enhanced copy")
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

    /// Comes last, once the RAW file and the normal photo have both arrived.
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor settings: AVCaptureResolvedPhotoSettings, error: Error?) {
        let id = settings.uniqueID
        DispatchQueue.main.async {
            let files = self.pending.removeValue(forKey: id)
            // With the editor about to open, the camera waits; otherwise it's free for the next photo.
            if !self.opensPhoto { self.isCapturing = false }
            self.photoQueue.async { self.process(files?.photo, raw: files?.raw) }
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
        if let scan {
            self.scan = nil
            // Search a copy on its own queue, so the camera never has to wait for it.
            let still = Renderer.thumbnail(CIImage(cvPixelBuffer: frame), longSide: 2400)
            let id = scanID
            scanQueue.async {
                let shots = BestShot.find(in: still, visible: scan.visible, aspect: scan.aspect, zoomRoom: scan.zoomRoom, progress: self.report, spotted: self.show)
                self.videoQueue.async { if id == self.scanID { self.scanned = (still, shots) } }
            }
        }
        if let done = scanned {
            scanned = nil
            let shift = Motion.shift(from: Renderer.thumbnail(done.frame, longSide: 640),
                                     to: Renderer.thumbnail(CIImage(cvPixelBuffer: frame), longSide: 640))
            let shots = done.shots.map { $0.moved(by: shift) }
            if let first = shots.first { startTracking(first.anchor) }
            DispatchQueue.main.async { self.found(shots) }
        }
        if let request = trackRequest { track(request, in: frame) }
    }

    private func startTracking(_ normalized: CGRect) {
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
        if let seen = request.results?.first as? VNDetectedObjectObservation, seen.confidence > 0.3 {
            weakFrames = 0
            request.inputObservation = seen
            let r = Geometry.flipped(seen.boundingBox)
            DispatchQueue.main.async { self.subjectMoved(to: r) }
        } else {
            weakFrames += 1
            guard weakFrames > 15 else { return }
            loseTrack()
        }
    }

    private func loseTrack() {
        trackRequest = nil
        // Two hops, so this lands after a `found` that is already on its way.
        DispatchQueue.main.async {
            DispatchQueue.main.async {
                if self.phase == .guiding { self.endFraming(hint: "Lost the subject. Tap ✦ to try again.") }
            }
        }
    }
}
