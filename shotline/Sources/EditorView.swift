import SwiftUI

struct EditorView: View {
    let image: CIImage
    let isSaved: Bool        // the starting version is already in Photos
    let id: UUID

    private enum Tab: String, CaseIterable { case looks = "Looks", adjust = "Adjust", effects = "Effects", frames = "Frames" }
    private struct Control: Identifiable {
        let id: String, icon: String, path: WritableKeyPath<Edits, Double>, range: ClosedRange<Double>
    }

    private static let adjustments: [Control] = [
        .init(id: "Auto", icon: "wand.and.stars", path: \.auto, range: 0...1),
        .init(id: "Exposure", icon: "plusminus.circle", path: \.exposure, range: -1...1),
        .init(id: "Contrast", icon: "circle.lefthalf.filled", path: \.contrast, range: -1...1),
        .init(id: "Highlights", icon: "sun.max", path: \.highlights, range: -1...0),
        .init(id: "Shadows", icon: "moon", path: \.shadows, range: -1...1),
        .init(id: "Color", icon: "drop.halffull", path: \.saturation, range: -1...1),
        .init(id: "Warmth", icon: "thermometer.medium", path: \.warmth, range: -1...1),
        .init(id: "Sharpness", icon: "triangle", path: \.sharpness, range: 0...1),
    ]
    private static let effects: [Control] = [
        .init(id: "Grain", icon: "circle.dotted", path: \.grain, range: 0...1),
        .init(id: "Vignette", icon: "circle.circle", path: \.vignette, range: 0...1),
        .init(id: "Glow", icon: "sparkle", path: \.glow, range: 0...1),
        .init(id: "Fade", icon: "cloud.fog", path: \.fade, range: 0...1),
        .init(id: "Light leak", icon: "sun.haze", path: \.leak, range: 0...1),
    ]

    @Environment(\.dismiss) private var dismiss
    @State private var tab = Tab.looks
    @State private var edits: Edits
    @State private var history: [Edits]
    @State private var step = 0
    @State private var small: CIImage?
    @State private var shown: CGImage?
    @State private var before: CGImage?
    @GestureState private var comparing = false
    @State private var thumbs: [Look: CGImage] = [:]
    @State private var adjusting = "Auto"
    @State private var effect = "Grain"
    @State private var saving = false
    @State private var confirmClose = false
    @State private var problem: String?
    @State private var liked: Bool?

    init(image: CIImage, edits start: Edits, isSaved: Bool = false, id: UUID = UUID()) {
        self.image = image
        self.isSaved = isSaved
        self.id = id
        _liked = State(initialValue: TasteStore.shared.liked(id))
        #if targetEnvironment(simulator)
        if Demo.screen == "adjust" { _tab = State(initialValue: .adjust) }
        if Demo.screen == "effects" { _tab = State(initialValue: .effects) }
        #endif
        _edits = State(initialValue: start)
        _history = State(initialValue: [start])
    }

    var body: some View {
        VStack(spacing: 16) {
            Group {
                if let shown = comparing ? before : shown { Image(decorative: shown, scale: 1).resizable().scaledToFit() } else { ProgressView() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .bottom) {
                Text(comparing ? "Original" : "Hold to see the original")
                    .font(.caption2.weight(.medium)).padding(.horizontal, 10).padding(.vertical, 5)
                    .background(.black.opacity(0.55), in: .capsule).padding(8)
            }
            .contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 0).updating($comparing) { _, on, _ in on = true })
            .overlay(alignment: .bottomTrailing) { rating }
            .padding(.horizontal, 16)
            tabs
            panel.frame(height: 150)
            bottomBar
        }
        .padding(.vertical, 8)
        .background(.black)
        .task(id: edits) { await refresh() }
        .task { await makeThumbs() }
        .confirmationDialog("Discard your changes?", isPresented: $confirmClose, titleVisibility: .visible) {
            Button("Discard", role: .destructive) { dismiss() }
        }
        .alert("Couldn't save", isPresented: .init(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK") {}
        } message: { Text(problem ?? "") }
    }

    // MARK: Pieces

    /// Teaches ✦ what to look for. Tapping the same thumb again takes it back.
    private var rating: some View {
        VStack(spacing: 8) {
            ForEach([true, false], id: \.self) { up in
                Button {
                    liked = liked == up ? nil : up
                    TasteStore.shared.rate(id, image, liked: liked)
                } label: {
                    Image(systemName: up ? "hand.thumbsup" : "hand.thumbsdown").symbolVariant(liked == up ? .fill : .none)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(liked == up ? .accent : .white)
                        .frame(width: 44, height: 44)
                        .background(.black.opacity(0.55), in: .circle)
                }
                .accessibilityLabel(up ? "More like this" : "Less like this")
                .accessibilityAddTraits(liked == up ? .isSelected : [])
            }
        }
        .buttonStyle(.plain)
        .padding(8)
        .sensoryFeedback(.selection, trigger: liked)
    }

    private var tabs: some View {
        HStack(spacing: 2) {
            ForEach(Tab.allCases, id: \.self) { t in
                Button { tab = t } label: {
                    Text(t.rawValue)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(tab == t ? .white : .secondary)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(tab == t ? Color.white.opacity(0.2) : .clear, in: .capsule)
                        .overlay(alignment: .topTrailing) {
                            if isUsed(t) { Circle().fill(.accent).frame(width: 5, height: 5).offset(x: -5, y: 4) }
                        }
                }
            }
        }
        .buttonStyle(.plain)
        .padding(3)
        .background(.white.opacity(0.08), in: .capsule)
    }

    private func isUsed(_ t: Tab) -> Bool {
        switch t {
        case .looks: edits.look != .original
        case .adjust: Self.adjustments.contains { edits[keyPath: $0.path] != 0 }
        case .effects: Self.effects.contains { edits[keyPath: $0.path] != 0 }
        case .frames: edits.border != .none
        }
    }

    @ViewBuilder private var panel: some View {
        switch tab {
        case .looks:
            VStack(spacing: 8) {
                strip {
                    ForEach(Look.allCases) { look in
                        tile(look.rawValue, isOn: edits.look == look) { edits.look = look; edits.strength = 1; commit() } content: {
                            if let t = thumbs[look] { Image(decorative: t, scale: 1).resizable().scaledToFill() } else { ProgressView() }
                        }
                    }
                }
                slider(\.strength, 0...1, label: "Strength")
                    .opacity(edits.look == .original ? 0 : 1)
                    .disabled(edits.look == .original)
            }
        case .adjust: controls(Self.adjustments, selection: $adjusting)
        case .effects: controls(Self.effects, selection: $effect)
        case .frames:
            strip {
                ForEach(Border.allCases) { border in
                    tile(border.rawValue, isOn: edits.border == border) {
                        edits.border = border; commit()
                    } content: { swatch(border) }
                }
            }
        }
    }

    private func swatch(_ border: Border) -> some View {
        ZStack {
            Color(white: 0.22)
            Rectangle().fill(border == .black ? .black : border == .none || border == .date ? .clear : .white)
                .frame(width: border == .square ? 48 : 42, height: border == .square ? 48 : 54)
            Rectangle().fill(.gray)
                .frame(width: border == .square ? 30 : 34, height: border == .polaroid || border == .specs ? 36 : border == .square ? 40 : 46)
                .offset(y: border == .polaroid || border == .specs ? -5 : 0)
            if border == .date { Text("12 25").font(.system(size: 8, weight: .bold)).foregroundStyle(.orange).offset(x: 5, y: 16) }
            if border == .specs { Text("f/1.8").font(.system(size: 7, weight: .bold)).foregroundStyle(.black).offset(y: 21) }
        }
    }

    private func strip(@ViewBuilder _ content: () -> some View) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) { content() }.padding(.horizontal, 18).padding(.vertical, 2)
        }
    }

    private func tile(_ name: String, isOn: Bool, action: @escaping () -> Void, @ViewBuilder content: () -> some View) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                content()
                    .frame(width: 66, height: 82)
                    .clipShape(.rect(cornerRadius: 8))
                    .overlay { RoundedRectangle(cornerRadius: 8).stroke(isOn ? .accent : .clear, lineWidth: 2) }
                Text(name).font(.caption2.weight(.medium)).foregroundStyle(isOn ? .accent : .secondary)
            }
        }
        .buttonStyle(.plain)
    }

    private func controls(_ list: [Control], selection: Binding<String>) -> some View {
        VStack(spacing: 12) {
            strip {
                ForEach(list) { c in
                    let isOn = c.id == selection.wrappedValue
                    Button { selection.wrappedValue = c.id } label: {
                        VStack(spacing: 6) {
                            Image(systemName: c.icon).font(.title3)
                                .frame(width: 50, height: 50)
                                .background(.white.opacity(isOn ? 0.2 : 0.08), in: .circle)
                            Text(c.id).font(.caption2.weight(.medium))
                        }
                        .foregroundStyle(isOn ? .accent : edits[keyPath: c.path] != 0 ? .white : .secondary)
                        .frame(minWidth: 62)
                    }
                    .buttonStyle(.plain)
                }
            }
            if let c = list.first(where: { $0.id == selection.wrappedValue }) { slider(c.path, c.range, label: c.id) }
        }
    }

    private func slider(_ path: WritableKeyPath<Edits, Double>, _ range: ClosedRange<Double>, label: String) -> some View {
        HStack(spacing: 14) {
            Slider(value: Binding(get: { edits[keyPath: path] }, set: { edits[keyPath: path] = $0 }), in: range) {
                Text(label)
            } onEditingChanged: { if !$0 { commit() } }
            Text("\(Int((edits[keyPath: path] * 100).rounded()))")
                .font(.footnote.monospacedDigit()).foregroundStyle(.secondary).frame(width: 40, alignment: .trailing)
        }
        .padding(.horizontal, 24)
    }

    private var bottomBar: some View {
        HStack {
            Button("Close") { if step > 0 { confirmClose = true } else { dismiss() } }
                .padding(.horizontal, 24).frame(height: 46)
                .background(.white.opacity(0.12), in: .capsule)
            Spacer()
            Button { go(-1) } label: { Image(systemName: "arrow.uturn.backward").frame(width: 44, height: 44) }
                .disabled(step == 0).opacity(step == 0 ? 0.3 : 1).accessibilityLabel("Undo")
            Button { go(1) } label: { Image(systemName: "arrow.uturn.forward").frame(width: 44, height: 44) }
                .disabled(step == history.count - 1).opacity(step == history.count - 1 ? 0.3 : 1).accessibilityLabel("Redo")
            Spacer()
            // Nothing changed since it was saved, so don't save a duplicate.
            let isDone = isSaved && edits == history[0]
            Button { if isDone { dismiss() } else { Task { await save() } } } label: {
                Group { if saving { ProgressView().tint(.black) } else { Label(isDone ? "Done" : "Save", systemImage: "checkmark") } }
                    .frame(width: 108, height: 46)
                    .background(.accent, in: .capsule)
                    .foregroundStyle(.black)
            }
        }
        .font(.callout.weight(.semibold))
        .buttonStyle(.plain)
        .disabled(saving)
        .padding(.horizontal, 18)
    }

    // MARK: Actions

    private func commit() {
        guard edits != history[step] else { return }
        history = Array(history[...step]) + [edits]
        step += 1
    }

    private func go(_ by: Int) {
        step += by
        edits = history[step]
    }

    private func refresh() async {
        let source = image, edits = edits
        if small == nil { small = await Task.detached { Renderer.thumbnail(source, longSide: 1400) }.value }
        if before == nil { before = small.flatMap(Renderer.cgImage) }
        guard let small, !Task.isCancelled else { return }
        let result = await Task.detached(priority: .userInitiated) { Renderer.cgImage(Renderer.render(small, edits)) }.value
        if !Task.isCancelled { shown = result }
    }

    private func makeThumbs() async {
        let source = image
        let tiny = await Task.detached { Renderer.thumbnail(source, longSide: 260) }.value
        for look in Look.allCases {
            thumbs[look] = await Task.detached { Renderer.cgImage(Renderer.render(tiny, Edits(look: look))) }.value
        }
    }

    private func save() async {
        saving = true
        defer { saving = false }
        let source = image, edits = edits
        guard let data = await Task.detached(operation: { Renderer.encode(source, edits) }).value else {
            problem = "The photo couldn't be processed."
            return
        }
        do {
            try await PhotoSaver.save([data])
            dismiss()
        } catch { problem = error.localizedDescription }
    }
}
