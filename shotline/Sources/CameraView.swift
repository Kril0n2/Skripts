import AVFoundation
import AVKit
import PhotosUI
import SwiftUI

struct CameraView: View {
    @StateObject private var camera = CameraModel()
    @ObservedObject private var tastes = TasteStore.shared
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("grid") private var grid = true
    @AppStorage("suggest") private var suggest = true
    @AppStorage("review") private var review = true
    @AppStorage("wide") private var wide = true
    @AppStorage("moves") private var moves = true
    @AppStorage("three") private var three = true
    @AppStorage("glances") private var glances = true
    @State private var confirmForget = false
    @State private var pose: String?
    @State private var picked: PhotosPickerItem?
    @State private var picking = false
    @State private var pinchStart: CGFloat?
    @State private var drag: Drag?

    private enum Drag { case resize(anchor: CGPoint), move(CGRect), draw(CGPoint) }

    private static let poses = ["figure.stand", "figure.wave", "figure.arms.open", "figure.walk", "figure.cooldown"]

    private var isFree: Bool { camera.phase == .idle || camera.phase == .framed }

    private var hint: String {
        camera.isPromising && camera.hint == CameraModel.idleHint ? "There's a good shot here. Tap ✦" : camera.hint
    }

    private var switches: [Bool] { [suggest, review, wide, three, glances] }

    private func applySwitches() {
        camera.findsShots = suggest
        camera.opensPhoto = review
        camera.scansWide = wide
        camera.takesThree = three
        camera.glances = glances
    }

    // In two parts: the compiler gives up on one long chain.
    var body: some View {
        screen
            .onAppear { applySwitches(); camera.start(); showDemo() }
            .onChange(of: switches) { applySwitches() }
            .confirmationDialog("Forget your thumbs up and down?", isPresented: $confirmForget, titleVisibility: .visible) {
                Button("Forget \(tastes.taste.ratings.count) ratings", role: .destructive) { tastes.forget() }
            }
    }

    private var screen: some View {
        VStack(spacing: 0) {
            topBar
            preview
            Text(hint)
                .font(.footnote.weight(.medium))
                .foregroundStyle(camera.phase == .idle ? Color.secondary : camera.phase == .framed ? .green : .accent)
                .padding(.top, 10)
            Spacer(minLength: 8)
            tools
            bottomBar
        }
        .background(.black)
        .onChange(of: scenePhase) {
            if scenePhase == .active, camera.editing == nil { camera.start() }
            if scenePhase == .background { camera.stop() }
        }
        .onChange(of: camera.editing?.id) { if camera.editing != nil { camera.stop() } }
        .onChange(of: picked) {
            guard let item = picked else { return }
            picked = nil
            Task {
                if let data = try? await item.loadTransferable(type: Data.self), let image = Renderer.load(data) {
                    camera.editing = Shot(image: image)
                } else {
                    camera.hint = "Couldn't open that photo."
                }
            }
        }
        .photosPicker(isPresented: $picking, selection: $picked, matching: .images)
        .fullScreenCover(item: $camera.editing, onDismiss: { camera.start() }) { shot in
            EditorView(image: shot.image, edits: shot.edits, isSaved: shot.isSaved, id: shot.id)
        }
        .onCameraCaptureEvent { event in if event.phase == .ended { camera.shutter() } }
        .sensoryFeedback(trigger: camera.phase) { _, new in
            switch new { case .guiding: .impact; case .framed: .success; default: nil }
        }
    }

    private func showDemo() {
        #if targetEnvironment(simulator)
        switch Demo.screen {
        case "guide", "framed", "scan":
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { camera.beginFraming() }
            if Demo.screen == "framed" { DispatchQueue.main.asyncAfter(deadline: .now() + 38) { camera.demoFramed() } }
        case .some: camera.editing = Shot(image: Demo.image, edits: Enhancer.best(for: Demo.image, style: .original))
        case nil: break
        }
        #endif
    }

    // MARK: Bars

    private var topBar: some View {
        HStack(spacing: 22) {
            Menu {
                Picker("Shape", selection: $camera.ratio) { ForEach(Ratio.allCases) { Text($0.rawValue).tag($0) } }
                if camera.canRaw { Toggle("ProRAW", systemImage: "r.square.on.square", isOn: $camera.raw) }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "rectangle.portrait")
                    VStack(alignment: .leading, spacing: 0) {
                        Text(camera.ratio.rawValue)
                        if camera.canRaw, camera.raw { Text("RAW").font(.system(size: 9, weight: .bold)).foregroundStyle(.accent) }
                    }
                }
            }
            .disabled(!isFree)
            Spacer()
            Button { camera.flash = camera.flash == .off ? .auto : camera.flash == .auto ? .on : .off } label: {
                Image(systemName: camera.flash == .off ? "bolt.slash" : camera.flash == .auto ? "bolt.badge.automatic" : "bolt.fill")
                    .foregroundStyle(camera.flash == .off ? .white : .accent)
            }
            .accessibilityLabel("Flash")
            Menu {
                Picker("Enhanced copy", selection: $camera.style) {
                    ForEach(Look.allCases) { Text($0 == .original ? "Auto" : $0.rawValue).tag($0) }
                }
            } label: {
                Image(systemName: "camera.aperture").foregroundStyle(camera.style == .original ? .white : .accent)
            }
            .accessibilityLabel("Enhanced copy style")
            Menu {
                Toggle("Grid and level", isOn: $grid)
                Toggle("Find shots automatically", isOn: $suggest)
                Toggle("Zoom out to scan", isOn: $wide)
                Toggle("Glow when there's a good shot", isOn: $glances)
                Toggle("Take 3 and keep the best", isOn: $three)
                Toggle("Suggest where to stand", isOn: $moves)
                Toggle("Open photos after taking them", isOn: $review)
                Button("Edit a photo", systemImage: "photo") { picking = true }
                if !tastes.taste.ratings.isEmpty {
                    Button("Forget my \(tastes.taste.ratings.count) ratings", systemImage: "trash", role: .destructive) { confirmForget = true }
                }
            } label: { Image(systemName: "ellipsis").frame(width: 28, height: 28) }
            .accessibilityLabel("More")
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(.white)
        .padding(.horizontal, 20)
        .frame(height: 44)
    }

    private var tools: some View {
        HStack(spacing: 34) {
            Button { camera.timer = camera.timer == 0 ? 3 : camera.timer == 3 ? 10 : 0 } label: {
                HStack(spacing: 4) {
                    Image(systemName: "timer")
                    if camera.timer > 0 { Text("\(camera.timer)s").font(.footnote.bold()) }
                }
                .foregroundStyle(camera.timer == 0 ? .white : .accent)
                .frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel("Timer")
            Button {
                let next = pose.flatMap { Self.poses.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
                pose = next < Self.poses.count ? Self.poses[next] : nil
            } label: {
                Image(systemName: pose ?? "figure.wave")
                    .foregroundStyle(pose == nil ? .white : .accent)
                    .frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel("Pose guide")
        }
        .font(.body)
    }

    private var bottomBar: some View {
        HStack {
            Button { if let last = camera.last { camera.editing = last } else { picking = true } } label: {
                Group {
                    if let thumbnail = camera.thumbnail { Image(uiImage: thumbnail).resizable().scaledToFill() }
                    else { Image(systemName: "photo").foregroundStyle(.white) }
                }
                .frame(width: 48, height: 48)
                .background(.white.opacity(0.12))
                .clipShape(.rect(cornerRadius: 10))
            }
            .accessibilityLabel("Last photo")
            Spacer()
            Button { camera.shutter() } label: {
                ZStack {
                    Circle().strokeBorder(.white, lineWidth: 4)
                    Circle().fill(.white).padding(7).scaleEffect(camera.isCapturing ? 0.85 : 1)
                    if camera.countdown != nil { Image(systemName: "stop.fill").foregroundStyle(.black) }
                }
                .frame(width: 74, height: 74)
            }
            .accessibilityLabel("Take photo")
            Spacer()
            framingButton
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 48)
        .padding(.bottom, 14)
    }

    private var framingButton: some View {
        let active = !isFree
        let icon = active ? "xmark" : camera.phase == .framed ? "arrow.clockwise" : "sparkles"
        return Button { active ? camera.cancelFraming() : camera.beginFraming() } label: {
            Image(systemName: icon)
                .font(.title3.weight(.semibold))
                .foregroundStyle(active ? .white : .accent)
                .frame(width: 56, height: 56)
                .background(active ? Color.white.opacity(0.12) : .accent.opacity(0.16), in: .circle)
                .background { if camera.isPromising, !active { Glow() } }
        }
        .accessibilityLabel(active ? "Cancel" : "Find the best shot")
    }

    // MARK: Preview

    private var preview: some View {
        Color.black
            .aspectRatio(camera.ratio.value, contentMode: .fit)
            .overlay { feed }
            .overlay { if grid { Grid3().stroke(.white.opacity(0.22), lineWidth: 0.7) } }
            // Out of the way while the scan or the box needs the middle.
            .overlay { if grid, camera.phase != .scanning, camera.phase != .guiding { LevelLine(tilt: camera.tilt) } }
            .overlay {
                if let pose {
                    Image(systemName: pose).resizable().scaledToFit().foregroundStyle(.white.opacity(0.35)).padding(50)
                }
            }
            .overlay {
                if camera.isCapturing {
                    Color.black.opacity(0.5)
                    HStack(spacing: 8) { ProgressView(); Text(camera.isExposing ? "Hold still" : "Developing").font(.footnote.weight(.semibold)) }
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background(.black.opacity(0.7), in: .capsule)
                }
            }
            .overlay { if camera.phase == .scanning { ScanSweep(); SpottedBoxes(things: camera.spotted) } }
            .overlay { FramingOverlay(phase: camera.phase, box: camera.box,
                                      shot: camera.shots.indices.contains(camera.shotIndex) ? camera.shots[camera.shotIndex] : nil, showsMove: moves) }
            .overlay {
                if let n = camera.countdown {
                    Text("\(n)").font(.system(size: 110, weight: .bold)).foregroundStyle(.white).shadow(radius: 8)
                }
            }
            .contentShape(.rect)
            .gesture(framingDrag)
            .simultaneousGesture(pinch)
            .overlay(alignment: .bottom) {
                if camera.phase == .guiding, camera.shots.count > 1 {
                    Button { camera.nextShot() } label: {
                        Label("Shot \(camera.shotIndex + 1) of \(camera.shots.count)", systemImage: "arrow.right.circle.fill")
                            .font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                            .padding(.horizontal, 16).frame(minHeight: 44)
                            .background(.black.opacity(0.6), in: .capsule)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Shows the next shot")
                    .padding(.bottom, 14)
                }
            }
            .overlay(alignment: .trailing) {
                if camera.phase == .guiding || camera.phase == .framed, camera.shots.indices.contains(camera.shotIndex) {
                    ShotThumbs(liked: tastes.liked(camera.shots[camera.shotIndex].id) == true) { camera.rate(liked: $0) }
                }
            }
            .overlay(alignment: .bottom) { if isFree { zoomBar.padding(.bottom, 14) } }
            .clipped()
            .onGeometryChange(for: CGSize.self) { $0.size } action: { camera.previewSize = $0 }
            .frame(maxWidth: .infinity)
    }

    @ViewBuilder private var feed: some View {
        switch camera.access {
        case .ready:
            #if targetEnvironment(simulator)
            Image(decorative: Renderer.cgImage(Demo.image)!, scale: 1).resizable().scaledToFill()
                .scaleEffect(max(camera.zoom, 1))
            #else
            PreviewLayerView(layer: camera.previewLayer)
            #endif
        case .denied:
            VStack(spacing: 14) {
                Text("Camera access is off.")
                Link("Open Settings", destination: URL(string: UIApplication.openSettingsURLString)!).foregroundStyle(.accent)
            }
        case .unavailable: Text("No camera found.")
        case .unknown: EmptyView()
        }
    }

    private var zoomBar: some View {
        let selected = Geometry.nearestPreset(to: camera.zoom, in: camera.presets)
        return HStack(spacing: 4) {
            ForEach(camera.presets, id: \.self) { preset in
                let isOn = preset == selected
                Button { camera.setZoom(preset, animated: true) } label: {
                    Text(Self.label(isOn ? camera.zoom : preset))
                        .font(.caption.bold().monospacedDigit())
                        .foregroundStyle(isOn ? .accent : .white)
                        .frame(minWidth: 38, minHeight: 38)
                        .background(.black.opacity(isOn ? 0.55 : 0.25), in: .circle)
                }
            }
            Button { camera.flip() } label: {
                Image(systemName: "arrow.triangle.2.circlepath.camera").font(.footnote).foregroundStyle(.white)
                    .frame(width: 38, height: 38)
            }
            .accessibilityLabel("Switch camera")
        }
        .buttonStyle(.plain)
        .padding(4)
        .background(.black.opacity(0.3), in: .capsule)
    }

    static func label(_ zoom: CGFloat) -> String {
        let text = String(format: "%.1f", zoom)
        if text.hasPrefix("0.") { return text.dropFirst() + "x" }
        return (text.hasSuffix(".0") ? String(text.dropLast(2)) : text) + "x"
    }

    // MARK: Gestures

    private var pinch: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                let start = pinchStart ?? camera.zoom
                pinchStart = start
                camera.pinch(to: start * value.magnification)
            }
            .onEnded { _ in pinchStart = nil }
    }

    private var framingDrag: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { v in
                let moved = hypot(v.translation.width, v.translation.height) > 8
                if camera.phase == .guiding, moved { camera.beginSizing() }
                guard camera.phase == .sizing else { return }
                let start = v.startLocation, size = camera.previewSize
                if drag == nil {
                    if let b = camera.box, hypot(b.maxX - start.x, b.maxY - start.y) < 32 {
                        drag = .resize(anchor: b.origin)
                    } else if let b = camera.box, b.contains(start) {
                        drag = .move(b)
                    } else {
                        drag = .draw(start)
                    }
                }
                guard moved else { return }
                switch drag {
                case .resize(let anchor), .draw(let anchor):
                    camera.box = Geometry.box(anchor: anchor, to: v.location, aspect: camera.ratio.value, in: size)
                case .move(let b): camera.box = Geometry.moved(b, by: v.translation, in: size)
                case nil: break
                }
            }
            .onEnded { v in
                defer { drag = nil }
                let tapped = hypot(v.translation.width, v.translation.height) <= 8
                if camera.phase == .sizing {
                    if tapped, case .draw = drag { return }
                    if drag != nil { camera.lock() }
                } else if tapped, isFree {
                    camera.focus(at: v.location)
                }
            }
    }
}

private struct Grid3: Shape {
    func path(in r: CGRect) -> Path {
        Path { p in
            for i in 1...2 {
                let x = r.width * CGFloat(i) / 3, y = r.height * CGFloat(i) / 3
                p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: r.height))
                p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: r.width, y: y))
            }
        }
    }
}

/// A soft pulse behind the ✦ button.
private struct Glow: View {
    @State private var bright = false

    var body: some View {
        Circle().fill(.accent).blur(radius: 14)
            .opacity(bright ? 0.75 : 0.3).scaleEffect(bright ? 1.25 : 1)
            .onAppear { withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { bright = true } }
            .transition(.opacity)
            .accessibilityHidden(true)
    }
}

/// A bright line sweeping the view for as long as the search needs.
private struct ScanSweep: View {
    @State private var down = false

    var body: some View {
        GeometryReader { geo in
            LinearGradient(colors: [.clear, .white.opacity(0.25), .white, .white.opacity(0.25), .clear], startPoint: .top, endPoint: .bottom)
                .frame(height: 46)
                .blur(radius: 2)
                .position(x: geo.size.width / 2, y: down ? geo.size.height : 0)
        }
        .onAppear { withAnimation(.easeInOut(duration: 1.3).repeatForever(autoreverses: true)) { down = true } }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Small labelled frames around everything the scan recognised.
private struct SpottedBoxes: View {
    let things: [BestShot.Spotted]

    var body: some View {
        GeometryReader { geo in
            ForEach(things.indices, id: \.self) { i in
                let r = things[i].rect
                RoundedRectangle(cornerRadius: 6).stroke(.white.opacity(0.85), lineWidth: 1.5)
                    .frame(width: r.width, height: r.height)
                    .position(x: r.midX, y: r.midY)
                // Kept inside the picture, so names at the sides aren't cut off.
                Text(things[i].name).font(.caption2.weight(.semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(.black.opacity(0.6), in: .rect(cornerRadius: 5))
                    .fixedSize()
                    .position(x: min(max(r.midX, 50), max(geo.size.width - 50, 50)), y: r.minY > 24 ? r.minY - 12 : r.minY + 12)
            }
        }
        .transition(.opacity)
        .animation(.easeOut(duration: 0.3), value: things.count)
        .allowsHitTesting(false)
    }
}

/// A line that stays level with the ground: yellow when the phone is straight.
private struct LevelLine: View {
    @ObservedObject var tilt: Tilt

    var body: some View {
        ZStack {
            if let d = tilt.degrees {
                Rectangle().fill(abs(d) < 1 ? Color.accent : .white.opacity(0.7))
                    .frame(width: 110, height: 1.5)
                    .rotationEffect(.degrees(-d))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct FramingOverlay: View {
    let phase: CameraModel.Phase
    let box: CGRect?
    let shot: BestShot.Result?
    var showsMove = true

    /// Under the box; above or inside it when there's no room, clear of the "Shot 1 of 3" button.
    private func captionY(_ box: CGRect, in height: CGFloat) -> CGFloat {
        let lowest = height - 88
        if box.maxY + 28 <= lowest { return box.maxY + 28 }
        if box.minY >= 56 { return box.minY - 28 }
        return min(box.maxY - 28, lowest)
    }

    private func caption(_ shot: BestShot.Result, color: Color) -> some View {
        VStack(spacing: 1) {
            Text(shot.sees).font(.footnote.bold()).foregroundStyle(color)
            Text(shot.why).font(.caption2.weight(.medium)).foregroundStyle(.white)
        }
        .lineLimit(1)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(.black.opacity(0.6), in: .rect(cornerRadius: 10))
        .fixedSize()
    }

    var body: some View {
        GeometryReader { geo in
            let middle = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
            if phase == .guiding, let box {
                Path { $0.move(to: CGPoint(x: box.midX, y: box.midY)); $0.addLine(to: middle) }
                    .stroke(.accent, style: StrokeStyle(lineWidth: 3, lineCap: .round, dash: [0.1, 8]))
            }
            if phase == .guiding || phase == .framed {
                Image(systemName: "plus").font(.title3).foregroundStyle(phase == .framed ? .green : .accent).position(middle)
            }
            if phase == .framed, let shot {
                // At the top, out of the picture's way.
                HStack(spacing: 10) {
                    Text(shot.sees).foregroundStyle(.white)
                    Rectangle().fill(.white.opacity(0.3)).frame(width: 1, height: 14)
                    Text("Ready").foregroundStyle(.green)
                }
                .font(.footnote.bold()).lineLimit(1)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(.black.opacity(0.6), in: .capsule)
                .fixedSize()
                .position(x: middle.x, y: 34)
            }
            if showsMove, phase == .guiding || phase == .framed, let move = shot?.move, !move.isEmpty {
                Label(move + ", then tap ✦", systemImage: "figure.walk")
                    .font(.caption.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
                    .foregroundStyle(.black)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(.white.opacity(0.9), in: .capsule)
                    .frame(maxWidth: geo.size.width - 16)
                    .position(x: middle.x, y: phase == .framed ? 72 : 26)
            }
            if let box {
                RoundedRectangle(cornerRadius: min(12, box.width / 4))
                    .stroke(.accent, lineWidth: 3)
                    .frame(width: box.width, height: box.height)
                    .position(x: box.midX, y: box.midY)
                if phase == .guiding, let shot {
                    caption(shot, color: .accent)
                        .position(x: min(max(box.midX, 125), geo.size.width - 125), y: captionY(box, in: geo.size.height))
                }
                if phase == .sizing {
                    Circle().fill(.accent).stroke(.black, lineWidth: 2).frame(width: 16, height: 16)
                        .position(x: box.maxX, y: box.maxY)
                }
            }
        }
        .allowsHitTesting(false)
    }
}

private struct PreviewLayerView: UIViewRepresentable {
    let layer: AVCaptureVideoPreviewLayer

    final class Host: UIView {
        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.sublayers?.first?.frame = bounds
            CATransaction.commit()
        }
    }

    func makeUIView(context: Context) -> Host {
        let view = Host()
        view.layer.addSublayer(layer)
        return view
    }
    func updateUIView(_ view: Host, context: Context) {}
}

/// Thumbs for the shot in the frame. Down shows another one straight away.
private struct ShotThumbs: View {
    let liked: Bool
    let rate: (Bool) -> Void

    var body: some View {
        VStack(spacing: 8) {
            ForEach([true, false], id: \.self) { up in
                Button { rate(up) } label: {
                    Image(systemName: up ? "hand.thumbsup" : "hand.thumbsdown").symbolVariant(up && liked ? .fill : .none)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(up && liked ? .accent : .white)
                        .frame(width: 44, height: 44)
                        .background(.black.opacity(0.55), in: .circle)
                }
                .accessibilityLabel(up ? "More shots like this" : "Not this one, show another")
                .accessibilityAddTraits(up && liked ? .isSelected : [])
            }
        }
        .buttonStyle(.plain)
        .padding(8)
        .sensoryFeedback(.selection, trigger: liked)
    }
}
