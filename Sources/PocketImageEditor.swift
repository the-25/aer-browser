#if AER_RELEASE_FEATURES || AER_BUILD_PREVIEW || AER_MUSIC_TESTING
import SwiftUI
import UniformTypeIdentifiers

struct PocketImageEditor: View {
    let session: PocketEditorSession
    let pocket: IslandPocket
    let palette: AerPalette
    let dismiss: () -> Void

    private enum Tool { case zoom, pan, crop, adjust, export }
    private enum Adjustment: String, CaseIterable { case brightness = "Brightness", contrast = "Contrast", saturation = "Saturation" }

    @State private var expanded = false
    @State private var closing = false
    @State private var applied = false
    @State private var busy = false
    @State private var error: String?
    @State private var saved = false
    @State private var detail: CGImage?
    @State private var rendered: CGImage?
    @State private var zoom: CGFloat = 1
    @State private var offset = CGSize.zero
    @GestureState private var drag = CGSize.zero
    @GestureState private var pinch: CGFloat = 1
    @State private var tool = Tool.zoom
    @State private var adjustment = Adjustment.brightness
    @State private var edits = PocketEdits()
    @State private var undo = [PocketEdits]()
    @State private var redo = [PocketEdits]()
    @State private var beforeDrag: PocketEdits?
    @State private var jpeg = false
    @State private var quality = 0.92

    private var original: CGImage { detail ?? session.source.image }
    private var image: CGImage { rendered ?? original }
    private var motion: Animation? { session.animated ? .spring(duration: 0.46, bounce: 0.055) : nil }
    private var previewEdits: PocketEdits {
        var value = edits
        if tool == .crop { value.crop = PocketEdits().crop }
        return value
    }

    private func close() {
        guard !closing, !busy else { return }
        closing = true
        withAnimation(motion, completionCriteria: .logicallyComplete) {
            expanded = false
        } completion: { dismiss() }
    }

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            ZStack {
                Rectangle().fill(.regularMaterial)
                    .overlay(Color(nsColor: .windowBackgroundColor).opacity(0.24))
                    .opacity(expanded ? 1 : 0)
                    .animation(session.animated ? .easeOut(duration: 0.26) : nil, value: expanded)
                island(size)
                canvas(size)
                header
                    .frame(width: min(size.width - 32, 560), height: 40)
                    .background(.thickMaterial, in: Capsule())
                    .position(x: expanded ? size.width / 2 : session.panel.midX, y: expanded ? 32 : session.panel.minY - 18)
                    .opacity(expanded ? 1 : 0)
                controls
                    .scaleEffect(expanded ? 1 : 0.9)
                    .position(x: size.width / 2, y: size.height - (expanded ? 72 : 32))
                    .opacity(expanded ? 1 : 0)
                    .animation(session.animated ? .spring(duration: 0.36, bounce: 0.08).delay(expanded ? 0.09 : 0) : nil, value: expanded)
            }
            .foregroundStyle(palette.ink)
            .clipped()
            .disabled(busy || closing)
            .preference(key: MusicPanelBounds.self, value: CGRect(origin: .zero, size: size))
            .background {
                PocketEvents { code in
                    if code == 53 { close() }
                    return true
                }
            }
            .onAppear {
                DispatchQueue.main.async {
                    guard !closing else { return }
                    withAnimation(motion) { expanded = true }
                }
            }
            .task {
                let loaded = await pocket.preview(session.item, pixels: 2048)
                if !Task.isCancelled { detail = loaded }
            }
            .task(id: PreviewKey(source: ObjectIdentifier(original), edits: previewEdits)) {
                let input = original, value = previewEdits
                if value == PocketEdits() { rendered = nil; return }
                do {
                    try await Task.sleep(for: .milliseconds(16))
                    let output = try await Task.detached(priority: .userInitiated) {
                        try PocketImageRenderer.preview(input, edits: value)
                    }.value
                    if !Task.isCancelled { rendered = output }
                } catch {
                    if !Task.isCancelled { self.error = error.localizedDescription }
                }
            }
            .alert(error ?? "", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {}
        }
    }

    private struct PreviewKey: Equatable {
        let source: ObjectIdentifier
        let edits: PocketEdits
    }

    private func island(_ size: CGSize) -> some View {
        RoundedRectangle(cornerRadius: 20, style: .continuous)
            .fill(.thickMaterial)
            .frame(width: expanded ? min(size.width - 32, 560) : session.panel.width,
                   height: expanded ? 40 : session.panel.height + 36)
            .position(x: expanded ? size.width / 2 : session.panel.midX,
                      y: expanded ? 32 : session.panel.midY - 18)
    }

    // Animate a single uniform scale so a wide image never changes aspect mid-flight.
    private func canvas(_ size: CGSize) -> some View {
        let origin = session.source.frame
        let displayed = closing && !applied ? session.source.image : image
        let ratio = CGFloat(displayed.width) / CGFloat(displayed.height)
        let width = max(1, min(size.width - 80, (size.height - 234) * ratio))
        let height = width / ratio
        let scale = min(5, max(0.25, zoom * pinch))
        let position = bounded(drag, in: size)
        return ZStack {
            Image(decorative: displayed, scale: 1)
                .resizable()
                .frame(width: width, height: height)
                .shadow(color: .black.opacity(expanded ? 0.13 : 0), radius: 18, y: 8)
                .overlay {
                    if tool == .crop && expanded {
                        PocketCropOverlay(rect: $edits.crop, begin: beginChange, end: endChange)
                    }
                }
                .scaleEffect(expanded ? scale : min(origin.width / width, origin.height / height))
                .position(x: expanded ? size.width / 2 + position.width : origin.midX,
                          y: expanded ? size.height / 2 - 28 + position.height : origin.midY)
            if tool != .crop {
                Color.clear.contentShape(Rectangle())
                    .gesture(DragGesture().updating($drag) { value, state, _ in
                        state = value.translation
                    }.onEnded { offset = bounded($0.translation, in: size) })
                    .simultaneousGesture(MagnifyGesture().updating($pinch) { value, state, _ in
                        state = value.magnification
                    }.onEnded { zoom = min(5, max(0.25, zoom * $0.magnification)) })
                    .onTapGesture(count: 2) { fit() }
            }
        }
    }

    private func bounded(_ translation: CGSize, in size: CGSize) -> CGSize {
        let x = max(0, size.width / 2 - 48), y = max(0, size.height / 2 - 132)
        return CGSize(width: min(x, max(-x, offset.width + translation.width)),
                      height: min(y, max(-y, offset.height + translation.height)))
    }

    private func fit() {
        zoom = 1
        offset = .zero
    }

    private func beginChange() {
        if beforeDrag == nil { beforeDrag = edits }
    }

    private func endChange() {
        defer { beforeDrag = nil }
        guard let previous = beforeDrag, previous != edits else { return }
        undo.append(previous)
        redo.removeAll()
    }

    private func change(_ update: (inout PocketEdits) -> Void) {
        beginChange()
        update(&edits)
        endChange()
    }

    private var header: some View {
        HStack(spacing: 8) {
            Button(AerL10n.string("Cancel"), action: close).inspectTabsLayout("editor-cancel")
            Spacer()
            Text(verbatim: session.item.file?.lastPathComponent ?? session.item.text)
                .fontWeight(.medium).lineLimit(1).truncationMode(.middle)
            Spacer()
            if busy { ProgressView().controlSize(.small) }
            Button {
                if edits == PocketEdits() { close() } else { output(to: nil) }
            } label: {
                Text(verbatim: AerL10n.string("Done")).fontWeight(.semibold)
                    .foregroundStyle(.white).padding(.horizontal, 14).frame(height: 28)
                    .background(palette.accent, in: Capsule())
            }
            .inspectTabsLayout("editor-done")
        }
        .padding(.leading, 16).padding(.trailing, 6).buttonStyle(.plain)
    }

    private var controls: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                switch tool {
                case .zoom:
                    PocketAction(symbol: "minus", label: "Zoom Out") { zoom = max(0.25, zoom / 1.25) }
                    Slider(value: $zoom, in: 0.25...5).frame(width: 144).accessibilityLabel(AerL10n.string("Zoom"))
                    PocketAction(symbol: "plus", label: "Zoom In") { zoom = min(5, zoom * 1.25) }
                        .inspectTabsLayout("editor-plus")
                    Text(verbatim: "\(Int((zoom * 100).rounded()))%").monospacedDigit().frame(width: 44)
                    PocketAction(symbol: "arrow.down.right.and.arrow.up.left", label: "Fit image", action: fit)
                case .pan:
                    Text(verbatim: AerL10n.string("Drag to move")).foregroundStyle(palette.subtle)
                    Divider().frame(height: 14)
                    Button(AerL10n.string("Center image")) { offset = .zero }
                case .crop:
                    Text(verbatim: AerL10n.string("Drag to crop")).foregroundStyle(palette.subtle)
                    Divider().frame(height: 14)
                    Button("1:1") { crop(1) }
                    Button("4:3") { crop(4.0 / 3) }
                    Button("16:9") { crop(16.0 / 9) }
                    PocketAction(symbol: "arrow.counterclockwise", label: "Reset") { change { $0.crop = PocketEdits().crop } }
                    PocketAction(symbol: "checkmark", label: "Done") { tool = .zoom }
                case .adjust:
                    adjustments
                case .export:
                    exportOptions
                }
            }
            .controlSize(.small).font(.system(size: 12)).padding(.horizontal, 12).frame(height: 38)
            .background(.thickMaterial, in: Capsule())
            HStack(spacing: 3) {
                icon("arrow.uturn.backward", "Undo") {
                    if let value = undo.popLast() { redo.append(edits); edits = value }
                }.disabled(undo.isEmpty).inspectTabsLayout("editor-undo")
                icon("arrow.uturn.forward", "Redo") {
                    if let value = redo.popLast() { undo.append(edits); edits = value }
                }.disabled(redo.isEmpty)
                Divider().frame(height: 20)
                icon("magnifyingglass", "Zoom", .zoom)
                icon("hand.draw", "Pan", .pan)
                icon("crop", "Crop", .crop)
                icon("rotate.right", "Rotate right") {
                    fit()
                    change {
                        let r = $0.crop
                        $0.crop = CGRect(x: 1 - r.maxY, y: r.minX, width: r.height, height: r.width)
                        $0.turns = ($0.turns + 1) % 4
                    }
                }.inspectTabsLayout("editor-rotate")
                icon("arrow.left.and.right", "Flip") {
                    change {
                        $0.flipped.toggle()
                        $0.turns = (4 - $0.turns) % 4
                        $0.crop.origin.x = 1 - $0.crop.maxX
                    }
                }
                icon("slider.horizontal.3", "Adjust", .adjust)
                Divider().frame(height: 20)
                icon("square.and.arrow.up", "Export", .export)
            }
            .padding(5).background(.thickMaterial, in: Capsule())
        }
        .buttonStyle(.plain).fixedSize()
        .shadow(color: .black.opacity(0.08), radius: 10, y: 4)
    }

    private func icon(_ symbol: String, _ label: String, _ mode: Tool? = nil,
                      action: @escaping () -> Void = {}) -> some View {
        let selected = mode == tool
        return Button {
            if let mode {
                if mode == .crop { fit() }
                tool = mode
            } else { action() }
        } label: {
            Image(systemName: symbol).font(.system(size: 15, weight: .medium))
                .frame(width: 38, height: 34)
                .foregroundStyle(selected ? palette.accent : palette.ink)
                .background(palette.accent.opacity(selected ? 0.13 : 0), in: Capsule())
                .contentShape(Capsule())
        }
        .help(AerL10n.string(label)).accessibilityLabel(AerL10n.string(label))
    }

    private func crop(_ ratio: CGFloat) {
        let aspect = CGFloat(original.width) / CGFloat(original.height)
        let fraction = ratio / (edits.turns.isMultiple(of: 2) ? aspect : 1 / aspect)
        let w = min(1, fraction), h = min(1, 1 / fraction)
        change { $0.crop = CGRect(x: (1 - w) / 2, y: (1 - h) / 2, width: w, height: h) }
    }

    @ViewBuilder private var adjustments: some View {
        let key: WritableKeyPath<PocketEdits, Double> = adjustment == .brightness ? \.brightness :
            (adjustment == .contrast ? \.contrast : \.saturation)
        Picker("", selection: $adjustment) {
            ForEach(Adjustment.allCases, id: \.self) { choice in
                Text(verbatim: AerL10n.string(choice.rawValue)).tag(choice)
            }
        }.labelsHidden().frame(width: 134)
        Slider(value: Binding(get: { edits[keyPath: key] }, set: { raw in
            // Slider(step:) draws a tick for every hundredth on macOS.
            let value = (raw * 100).rounded() / 100
            if beforeDrag == nil { change { $0[keyPath: key] = value } }
            else { edits[keyPath: key] = value }
        }), in: adjustment == .brightness ? -0.5...0.5 : 0...2) { active in
            if active { beginChange() } else { endChange() }
        }.frame(width: 142).accessibilityLabel(AerL10n.string(adjustment.rawValue))
        Text(verbatim: String(format: "%+.0f", (edits[keyPath: key] - PocketEdits()[keyPath: key]) * 100))
            .monospacedDigit().frame(width: 38)
        PocketAction(symbol: "arrow.counterclockwise", label: "Reset") {
            change { $0[keyPath: key] = PocketEdits()[keyPath: key] }
        }
    }

    @ViewBuilder private var exportOptions: some View {
        Picker(AerL10n.string("Format"), selection: $jpeg) {
            Text("PNG").tag(false)
            Text("JPEG").tag(true)
        }.labelsHidden().pickerStyle(.segmented).frame(width: 116)
        if jpeg {
            Slider(value: $quality, in: 0.1...1).frame(width: 100)
                .accessibilityLabel(AerL10n.string("Quality"))
            Text(verbatim: "\(Int((quality * 100).rounded()))%").monospacedDigit()
        }
        Button { saveCopy() } label: {
            Label(AerL10n.string(saved ? "Saved" : "Save a copy"), systemImage: saved ? "checkmark" : "arrow.down.to.line")
                .fontWeight(.medium).padding(.horizontal, 8)
        }
        .task(id: saved) {
            if saved {
                try? await Task.sleep(for: .seconds(2))
                if !Task.isCancelled { saved = false }
            }
        }
    }

    private func saveCopy() {
        guard let file = session.item.file else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [jpeg ? .jpeg : .png]
        panel.nameFieldStringValue = file.deletingPathExtension().lastPathComponent + (jpeg ? "-edited.jpg" : "-edited.png")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard url.resolvingSymlinksInPath().standardizedFileURL != file.resolvingSymlinksInPath().standardizedFileURL else {
            error = AerL10n.string("Choose a different file to keep the original.")
            return
        }
        output(to: url)
    }

    private func output(to destination: URL?) {
        guard !busy, let file = session.item.file else { return }
        busy = true
        let value = edits, useJPEG = destination != nil && jpeg, compression = quality
        Task { @MainActor in
            do {
                let copy = try await Task.detached(priority: .userInitiated) { () throws -> PocketItem? in
                    let data = try PocketImageRenderer.encode(file, edits: value, jpeg: useJPEG, quality: compression)
                    if let destination {
                        try data.write(to: destination, options: .atomic)
                        return nil
                    }
                    guard let result = PocketItem(imageData: data, name: file.deletingPathExtension().lastPathComponent) else { throw CocoaError(.fileWriteUnknown) }
                    return result
                }.value
                busy = false
                if let copy {
                    applied = true
                    if tool == .crop { rendered = copy.thumbnail ?? rendered }
                    pocket.applyImage(copy, to: session.item.id)
                    close()
                } else { saved = true }
            } catch {
                busy = false
                self.error = error.localizedDescription
            }
        }
    }
}

private struct PocketCropOverlay: View {
    @Binding var rect: CGRect
    let begin: () -> Void
    let end: () -> Void
    @State private var start: CGRect?

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let box = rect.applying(CGAffineTransform(scaleX: size.width, y: size.height))
            Canvas { context, _ in
                var mask = Path(CGRect(origin: .zero, size: size))
                mask.addRect(box)
                context.fill(mask, with: .color(.black.opacity(0.52)), style: FillStyle(eoFill: true))
                context.stroke(Path(box), with: .color(.white), lineWidth: 1.5)
                var grid = Path()
                for i in 1...2 {
                    let x = box.minX + box.width * CGFloat(i) / 3
                    let y = box.minY + box.height * CGFloat(i) / 3
                    grid.move(to: CGPoint(x: x, y: box.minY))
                    grid.addLine(to: CGPoint(x: x, y: box.maxY))
                    grid.move(to: CGPoint(x: box.minX, y: y))
                    grid.addLine(to: CGPoint(x: box.maxX, y: y))
                }
                context.stroke(grid, with: .color(.white.opacity(0.65)), lineWidth: 0.7)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 2).onChanged { event in
                if start == nil { begin(); start = rect }
                guard let start else { return }
                let a = CGPoint(x: event.startLocation.x / size.width, y: event.startLocation.y / size.height)
                if start != PocketEdits().crop && start.contains(a) {
                    rect.origin = CGPoint(x: min(1 - start.width, max(0, start.minX + event.translation.width / size.width)),
                                          y: min(1 - start.height, max(0, start.minY + event.translation.height / size.height)))
                } else {
                    let x = min(1, max(0, event.location.x / size.width))
                    let y = min(1, max(0, event.location.y / size.height))
                    if abs(x - a.x) > 0.01 && abs(y - a.y) > 0.01 {
                        rect = CGRect(x: min(x, a.x), y: min(y, a.y), width: abs(x - a.x), height: abs(y - a.y))
                    }
                }
            }.onEnded { _ in start = nil; end() })
        }
    }
}
#endif
