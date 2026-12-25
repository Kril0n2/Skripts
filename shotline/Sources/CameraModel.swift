import AVFoundation
import SwiftUI
import Vision

struct Shot: Identifiable {
    let id = UUID()
    let image: CIImage
    var look = Look.original
}

enum Ratio: String, CaseIterable, Identifiable {
    case classic = "3:4", square = "1:1", tall = "9:16"
    var id: String { rawValue }
    var value: CGFloat {
        switch self { case .classic: 3 / 4; case .square: 1; case .tall: 9 / 16 }
    }
}

/// `@Published` state is only touched on main, the session on `sessionQueue`, and tracking on `videoQueue`.
final class CameraModel: NSObject, ObservableObject {
    enum Access { case unknown, ready, denied, unavailable }
    enum Phase { case idle, sizing, guiding, framed }

    @Published var access = Access.unknown
    @Published var phase = Phase.idle
    @Published var hint = CameraModel.idleHint
    @Published var box: CGRect?              // in preview points
    @Published var ratio = Ratio.classic
    @Published var flash = AVCaptureDevice.FlashMode.off
    @Published var timer = 0
    @Published var countdown: Int?
    @Published var zoom: CGFloat = 1         // as shown to the user: 0.5, 1, 2...
    @Published var presets: [CGFloat] = [0.5, 1, 2, 4, 8]
    @Published var shot: Shot?
    @Published var isCapturing = false

    static let idleHint = "Tap ✦ to scan a new scene"
    static let sizingHint = "Size the frame. It locks when you let go."

    let session = AVCaptureSession()
    let previewLayer = AVCaptureVideoPreviewLayer()
    var previewSize = CGSize.zero
    var suggestsFrames = true

    private let sessionQueue = DispatchQueue(label: "camera.session")
    private let videoQueue = DispatchQueue(label: "camera.video")
    private let photoOutput = AVCapturePhotoOutput()
    private let videoOutput = AVCaptureVideoDataOutput()

    // Main
    private var sourceSize = CGSize(width: 3, height: 4)
    private var zoomLimits: ClosedRange<CGFloat> = 0.5...20
    private var zoomBeforeFraming: CGFloat = 1
    private var alignedFrames = 0
    private var countdownTask: Task<Void, Never>?
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var rotationObserver: NSKeyValueObservation?
    private var zoomObserver: NSKeyValueObservation?
    private var position = AVCaptureDevice.Position.back

    // Session queue
    private var device: AVCaptureDevice?

    // Video queue
    private var trackRequest: VNTrackObjectRequest?
    private var trackHandler = VNSequenceRequestHandler()
    private var weakFrames = 0
    private var wantsSuggestion = false
    private var lastSourceSize = CGSize.zero

    override init() {
        super.init()
        previewLayer.session = session
        previewLayer.videoGravity = .resizeAspectFill
    }

    // MARK: Session

    func start() {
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
        session.commitConfiguration()
        device = camera

        let factor = camera.displayVideoZoomFactorMultiplier
        let low = camera.minAvailableVideoZoomFactor * factor
        let high = max(low, min(camera.maxAvailableVideoZoomFactor * factor, 20))
        setZoom(1, animated: false)

        DispatchQueue.main.async {
            self.access = .ready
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

    func beginSizing() {
        if phase == .framed { setZoom(zoomBeforeFraming, animated: true) }
        box = nil
        phase = .sizing
        hint = Self.sizingHint
        if suggestsFrames {
            // Let a zoom-out finish before looking at the scene.
            videoQueue.asyncAfter(deadline: .now() + 0.3) { self.wantsSuggestion = true }
        }
    }

    func cancelFraming() {
        if phase == .framed { setZoom(zoomBeforeFraming, animated: true) }
        endFraming(hint: Self.idleHint)
    }

    private func endFraming(hint: String) {
        phase = .idle
        box = nil
        self.hint = hint
        stopTracking()
    }

    private func stopTracking() {
        videoQueue.async { self.trackRequest = nil; self.wantsSuggestion = false }
    }

    /// The subject inside `box` is now followed until it reaches the middle of the frame.
    func lock() {
        guard phase == .sizing, let box, previewSize.width > 0 else { return }
        phase = .guiding
        hint = "Move until the frame meets the +"
        alignedFrames = 0
        zoomBeforeFraming = zoom
        focus(at: CGPoint(x: box.midX, y: box.midY))
        let normalized = Geometry.normalizedRect(view: box, source: sourceSize, view: previewSize)
        let seed = Geometry.flipped(normalized).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        videoQueue.async {
            self.wantsSuggestion = false
            self.weakFrames = 0
            self.trackHandler = VNSequenceRequestHandler()
            let request = VNTrackObjectRequest(detectedObjectObservation: VNDetectedObjectObservation(boundingBox: seed))
            request.trackingLevel = .accurate
            self.trackRequest = request
        }
    }

    private func subjectMoved(to normalized: CGRect) {
        guard phase == .guiding, let old = box else { return }
        let r = Geometry.viewRect(normalized: normalized, source: sourceSize, view: previewSize)
        // Follow the position only: the size is the framing the user chose.
        let now = CGRect(x: r.midX - old.width / 2, y: r.midY - old.height / 2, width: old.width, height: old.height)
        box = now
        let aligned = Geometry.isAligned(center: CGPoint(x: now.midX, y: now.midY), box: now.size, view: previewSize)
        alignedFrames = aligned ? alignedFrames + 1 : 0
        if alignedFrames >= 4 { zoomIn(on: now.size) }
    }

    private func zoomIn(on size: CGSize) {
        stopTracking()
        phase = .framed
        box = nil
        hint = "Framed. Take the shot."
        setZoom(Geometry.targetZoom(current: zoom, box: size, view: previewSize, max: zoomLimits.upperBound), animated: true)
    }

    private func suggested(_ normalized: CGRect) {
        guard phase == .sizing, box == nil, previewSize.width > 0 else { return }
        let r = Geometry.viewRect(normalized: normalized, source: sourceSize, view: previewSize)
        box = Geometry.box(around: r, aspect: ratio.value, in: previewSize)
        hint = "Tap the frame to use it, or size your own."
    }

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
        guard access == .ready, !isCapturing, shot == nil else { return }
        #if targetEnvironment(simulator)
        finish(Demo.image)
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
            let settings = AVCapturePhotoSettings()
            settings.photoQualityPrioritization = .quality
            if self.photoOutput.supportedFlashModes.contains(flash) { settings.flashMode = flash }
            self.photoOutput.capturePhoto(with: settings, delegate: self)
        }
        #endif
    }

    private func finish(_ image: CIImage?) {
        isCapturing = false
        guard let image else { hint = "That photo failed. Try again."; return }
        shot = Shot(image: Renderer.crop(image, portraitAspect: ratio.value))
    }
}

extension CameraModel: AVCapturePhotoCaptureDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let image = error == nil ? photo.fileDataRepresentation().flatMap(Renderer.load) : nil
        DispatchQueue.main.async { self.finish(image) }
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
        if wantsSuggestion {
            wantsSuggestion = false
            if let r = Self.findSubject(in: frame) {
                DispatchQueue.main.async { self.suggested(Geometry.flipped(r)) }
            }
        }
        if let request = trackRequest { track(request, in: frame) }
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
            trackRequest = nil
            DispatchQueue.main.async {
                if self.phase == .guiding { self.endFraming(hint: "Lost the subject. Tap ✦ to try again.") }
            }
        }
    }

    /// Animals first, then people, then whatever draws the eye.
    private static func findSubject(in frame: CVPixelBuffer) -> CGRect? {
        let animals = VNRecognizeAnimalsRequest()
        let people = VNDetectHumanRectanglesRequest()
        people.upperBodyOnly = false
        let salient = VNGenerateAttentionBasedSaliencyImageRequest()
        let handler = VNImageRequestHandler(cvPixelBuffer: frame)
        for request in [animals, people, salient] as [VNRequest] { try? handler.perform([request]) }
        let area = { (r: CGRect) in r.width * r.height }
        let biggest = { (rects: [CGRect]) in rects.max { area($0) < area($1) } }
        return biggest(animals.results?.map(\.boundingBox) ?? [])
            ?? biggest(people.results?.map(\.boundingBox) ?? [])
            ?? biggest(salient.results?.first?.salientObjects?.map(\.boundingBox) ?? [])
    }
}
