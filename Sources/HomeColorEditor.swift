// Lucian UX/UI Prompt #479 · MIT License (c) 2026 Seokwoooo · https://lucianlabs.dev/uxui-prompt/#479
import SwiftUI

struct HomeBackgroundColorEditor: View {
    private enum Target: String { case solid, start, end }

    @Binding var colors: HomeBackgroundColors
    let palette: AerPalette
    let animates: Bool
    let commit: () -> Void
    @State private var openTarget: Target?
    @FocusState private var focusedChip: Target?
    @FocusState private var focusedAdjustment: String?
    @State private var pointerFocusedAdjustment: String?

    private var gradient: Bool { colors.mode == .gradient }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 6) {
                if gradient {
                    colorChip(.start, name: "Start color")
                    colorChip(.end, name: "End color")
                } else {
                    colorChip(.solid, name: "Background color")
                }
            }
            .accessibilityElement(children: .contain)

            VStack(alignment: .leading, spacing: 8) {
                adjustment("Brightness", key: \.brightness, identifier: "brightness")
                adjustment("Saturation", key: \.saturation, identifier: "saturation")
                if gradient {
                    adjustment("Gradient contrast", key: \.contrast, identifier: "contrast")
                }
                Button {
                    var next = colors
                    next.resetAdjustments()
                    colors = next
                    commit()
                } label: {
                    Label(AerL10n.string("Reset color adjustments"), systemImage: "arrow.counterclockwise")
                }
                .buttonStyle(.borderless)
                .font(.system(size: 11, weight: .medium))
                .disabled(!colors.hasAdjustments)
                .accessibilityIdentifier("aer-home-color-reset")
                .inspectTabsLayout("home-color-reset")
            }
            .frame(maxWidth: 420, alignment: .leading)

            if gradient {
                Picker(AerL10n.string("Gradient direction"), selection: Binding(get: { colors.direction }, set: {
                    colors.direction = $0
                    commit()
                })) {
                    Text(AerL10n.string("Diagonal")).tag(HomeBackgroundColors.Direction.diagonal)
                    Text(AerL10n.string("Horizontal")).tag(HomeBackgroundColors.Direction.horizontal)
                    Text(AerL10n.string("Vertical")).tag(HomeBackgroundColors.Direction.vertical)
                }
                .fixedSize()
                .accessibilityIdentifier("aer-home-gradient-direction")
                .inspectTabsLayout("home-gradient-direction")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: focusedAdjustment) { _, current in
            if pointerFocusedAdjustment != current { pointerFocusedAdjustment = nil }
        }
    }

    private func colorBinding(_ target: Target) -> Binding<UInt32> {
        let key: WritableKeyPath<HomeBackgroundColors, UInt32> = switch target {
        case .solid: \.solid
        case .start: \.start
        case .end: \.end
        }
        return $colors[dynamicMember: key]
    }

    private func resolved(_ target: Target) -> UInt32 {
        switch target {
        case .solid: return colors.resolvedSolid
        case .start: return colors.resolvedGradient.start
        case .end: return colors.resolvedGradient.end
        }
    }

    private func colorChip(_ target: Target, name: String) -> some View {
        let selected = openTarget == target
        return Button {
            togglePicker(target)
        } label: {
            HStack(spacing: 7) {
                Circle().fill(Color(hex: resolved(target))).frame(width: 14, height: 14)
                    .overlay { Circle().strokeBorder(.black.opacity(0.15), lineWidth: 1) }
                Text(AerL10n.string(name))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.ink)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(palette.subtle)
            }
            .padding(.horizontal, 9)
            .frame(minHeight: 29)
            .background(selected ? palette.accent.opacity(0.11) : .clear, in: RoundedRectangle(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(selected ? palette.accent.opacity(0.45) : palette.rule) }
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .focusable()
        .focused($focusedChip, equals: target)
        .onKeyPress(keys: [.space, .return]) { _ in
            togglePicker(target)
            return .handled
        }
        .accessibilityHint(AerL10n.string("Open the color picker"))
        .accessibilityIdentifier("aer-home-color-endpoint-\(target.rawValue)")
        .inspectTabsLayout("home-color-endpoint-\(target.rawValue)")
        .popover(isPresented: Binding(get: { openTarget == target }, set: { presented in
            if presented { openTarget = target }
            else { closePicker(target, restoreFocus: false) }
        }), arrowEdge: .bottom) {
            HomeHSVPicker(original: colorBinding(target), preview: resolved(target), palette: palette,
                          animates: animates, commit: commit,
                          close: { closePicker(target, restoreFocus: true) })
                .id(target)
        }
    }

    private func togglePicker(_ target: Target) {
        if openTarget == target {
            closePicker(target, restoreFocus: true)
        } else {
            if openTarget != nil { commit() }
            focusedChip = target
            openTarget = target
        }
    }

    private func closePicker(_ target: Target, restoreFocus: Bool) {
        guard openTarget == target else { return }
        openTarget = nil
        commit()
        if restoreFocus {
            DispatchQueue.main.async { focusedChip = target }
        }
    }

    private func adjustmentSlider(_ title: String, key: WritableKeyPath<HomeBackgroundColors, Int>,
                                  identifier: String) -> some View {
        // An explicit step causes SwiftUI on macOS to paint a tick at every
        // position. Keep a continuous native track and quantize only the data.
        Slider(value: Binding(get: { Double(colors[keyPath: key]) }, set: {
            colors[keyPath: key] = Int($0.rounded())
        }), in: -100...100, onEditingChanged: { editing in
            if editing {
                // Keep arrow keys available after clicking the track without
                // painting SwiftUI's focus halo at the previous thumb position.
                pointerFocusedAdjustment = identifier
                focusedAdjustment = identifier
            } else {
                commit()
            }
        }) {
            Text(AerL10n.string(title))
        }
        .focusable()
        .focusEffectDisabled()
        .focused($focusedAdjustment, equals: identifier)
        .overlay {
            if focusedAdjustment == identifier && pointerFocusedAdjustment != identifier {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color(nsColor: .keyboardFocusIndicatorColor), lineWidth: 2)
                    .padding(-2)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow, .home, .end]) { press in
            switch press.key {
            case .leftArrow, .downArrow: adjustSlider(key, by: -1)
            case .rightArrow, .upArrow: adjustSlider(key, by: 1)
            case .home: colors[keyPath: key] = -100
            case .end: colors[keyPath: key] = 100
            default: return .ignored
            }
            pointerFocusedAdjustment = nil
            return .handled
        }
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: adjustSlider(key, by: 1)
            case .decrement: adjustSlider(key, by: -1)
            @unknown default: break
            }
        }
    }

    private func adjustSlider(_ key: WritableKeyPath<HomeBackgroundColors, Int>, by delta: Int) {
        colors[keyPath: key] = max(-100, min(100, colors[keyPath: key] + delta))
    }

    private func adjustment(_ title: String, key: WritableKeyPath<HomeBackgroundColors, Int>, identifier: String) -> some View {
        let current = colors[keyPath: key]
        return HStack(spacing: 10) {
            Text(AerL10n.string(title))
                .font(.system(size: 12))
                .foregroundStyle(palette.ink)
                .frame(width: 122, alignment: .leading)
                .accessibilityHidden(true)
            adjustmentSlider(title, key: key, identifier: identifier)
            .labelsHidden()
            .controlSize(.small)
            .accessibilityValue("\(current)%")
            .accessibilityIdentifier("aer-home-color-\(identifier)")
            .inspectTabsLayout("home-color-adjust-\(identifier)")
            Text(current == 0 ? "0%" : String(format: "%+d%%", current))
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(palette.subtle)
                .frame(width: 37, alignment: .trailing)
                .accessibilityHidden(true)
        }
    }
}

private struct PickerHSV: Equatable {
    var hue: Double
    var saturation: Double
    var value: Double

    init(_ color: UInt32, retaining previousHue: Double = 0) {
        let rgb = HomeColorRGB(color)
        hue = rgb.hue ?? previousHue
        value = max(rgb.red, rgb.green, rgb.blue)
        saturation = value == 0 ? 0 : (value - min(rgb.red, rgb.green, rgb.blue)) / value
    }

    var rgb: HomeColorRGB {
        let chroma = value * saturation
        return HomeColorRGB.fromHue(hue, chroma: chroma, minimum: value - chroma)
    }

    var pureHue: HomeColorRGB { HomeColorRGB.fromHue(hue, chroma: 1, minimum: 0) }
}

private struct HomeHSVPicker: View {
    private enum Input: Hashable { case plane, hue, hex }
    private static let swatches: [UInt32] = [0xFF5A5F, 0xFFB020, 0x16C784, 0x2F80ED]
    private static let rainbow: [Color] = [0xFF0000, 0xFFFF00, 0x00FF00, 0x00FFFF, 0x0000FF, 0xFF00FF, 0xFF0000].map(Color.init(hex:))

    @Binding var original: UInt32
    let preview: UInt32
    let palette: AerPalette
    let animates: Bool
    let commit: () -> Void
    let close: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focus: Input?
    @State private var hsv: PickerHSV
    @State private var hexDraft: String
    @State private var invalid = false
    @State private var pressed: Input?
    @State private var didDrag = false

    init(original: Binding<UInt32>, preview: UInt32, palette: AerPalette, animates: Bool,
         commit: @escaping () -> Void, close: @escaping () -> Void) {
        self._original = original
        self.preview = preview
        self.palette = palette
        self.animates = animates
        self.commit = commit
        self.close = close
        self._hsv = State(initialValue: PickerHSV(original.wrappedValue))
        self._hexDraft = State(initialValue: Self.hex(original.wrappedValue))
    }

    private var effects: Bool { animates && !reduceMotion }
    private var moveSpring: Animation? { effects ? .spring(response: 0.55, dampingFraction: 0.63) : nil }
    private var pressSpring: Animation? { effects ? .spring(response: 0.45, dampingFraction: 0.52) : nil }
    private static func hex(_ color: UInt32) -> String { String(format: "%06X", color) }

    var body: some View {
        VStack(spacing: 14) {
            surface(.plane).frame(height: 140)
            surface(.hue).frame(height: 14)
            controls
        }
        .padding(14)
        .frame(width: 284)
        .background(palette.floating)
        .accessibilityElement(children: .contain)
        .inspectTabsLayout("home-color-editor")
        .onExitCommand(perform: close)
        .onChange(of: original) { _, updated in
            if hsv.rgb.hex != updated { move(to: PickerHSV(updated, retaining: hsv.hue), animate: true) }
            if focus != .hex { hexDraft = Self.hex(updated) }
        }
        .onChange(of: focus) { previous, next in
            // Six digits already apply live. A pending shorter or invalid
            // draft must not change the color when the popover loses focus.
            if previous == .hex && next != .hex {
                invalid = false
                hexDraft = Self.hex(original)
            }
        }
    }

    private func surface(_ input: Input) -> some View {
        GeometryReader { geometry in
            let size = geometry.size
            let isPlane = input == .plane
            let outline = RoundedRectangle(cornerRadius: isPlane ? 12 : 7)
            ZStack {
                if isPlane {
                    LinearGradient(colors: [.white, hsv.pureHue.color], startPoint: .leading, endPoint: .trailing)
                        .overlay { LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom) }
                        .clipShape(outline)
                } else {
                    LinearGradient(colors: Self.rainbow, startPoint: .leading, endPoint: .trailing)
                        .clipShape(outline)
                }
                outline.strokeBorder(.black.opacity(0.13), lineWidth: 1)
                marker(input, color: isPlane ? hsv.rgb.color : hsv.pureHue.color)
                    .position(x: size.width * (isPlane ? hsv.saturation : hsv.hue),
                              y: size.height * (isPlane ? 1 - hsv.value : 0.5))
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { sample in
                    let first = pressed != input
                    if first {
                        focus = input
                        didDrag = false
                        pressed = input
                    }
                    if abs(sample.translation.width) + abs(sample.translation.height) > 3 { didDrag = true }
                    // A held pointer owns the marker immediately; only
                    // discrete swatch/HEX/keyboard changes slide into place.
                    setPointer(sample.location, in: size, input: input, animate: false)
                }
                .onEnded { sample in
                    if pressed != input {
                        focus = input
                        setPointer(sample.location, in: size, input: input, animate: false)
                    } else if didDrag {
                        setPointer(sample.location, in: size, input: input, animate: false)
                    }
                    pressed = nil
                    didDrag = false
                    commit()
                })
        }
        .focusable()
        .focusEffectDisabled()
        .focused($focus, equals: input)
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow, .home, .end]) {
            keyboard($0, input: input)
        }
        .accessibilityLabel(AerL10n.string(input == .plane ? "Color saturation and value" : "Color hue"))
        .accessibilityValue(input == .plane ?
                            AerL10n.format("Saturation %d%%, value %d%%", Int((hsv.saturation * 100).rounded()), Int((hsv.value * 100).rounded())) :
                            "\(Int((hsv.hue * 359).rounded()))°")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: adjust(input: input, x: 0, y: 0.04)
            case .decrement: adjust(input: input, x: 0, y: -0.04)
            @unknown default: break
            }
        }
        .accessibilityIdentifier(input == .plane ? "aer-home-color-sv" : "aer-home-color-hue")
        .inspectTabsLayout(input == .plane ? "home-color-sv" : "home-color-hue")
    }

    private func marker(_ input: Input, color: Color) -> some View {
        Circle().fill(color)
            .frame(width: 20, height: 20)
            .overlay { Circle().strokeBorder(.white, lineWidth: 2.5) }
            .overlay {
                Circle().strokeBorder(focus == input ? palette.accent : .black.opacity(0.30), lineWidth: 1)
                    .padding(-1)
            }
            .shadow(color: .black.opacity(0.35), radius: 4, y: 2)
            .scaleEffect(pressed == input ? 1.28 : 1)
            .animation(pressSpring, value: pressed == input)
    }

    private var controls: some View {
        HStack(spacing: 8) {
            let chip = HomeColorRGB(preview)
            Text("Aa")
                .font(.system(size: 14, weight: .heavy))
                .foregroundStyle(chip.prefersLightInk() ? Color.white : Color.black)
                .frame(width: 42, height: 32)
                .background(chip.color, in: RoundedRectangle(cornerRadius: 9))
                .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(.black.opacity(0.12), lineWidth: 1) }
                .accessibilityLabel(AerL10n.string("Color preview"))
                .inspectTabsLayout("home-color-preview")
            HStack(spacing: 2) {
                Text("#").foregroundStyle(palette.subtle).accessibilityHidden(true)
                TextField("", text: $hexDraft)
                    .textFieldStyle(.plain)
                    .disableAutocorrection(true)
                    .foregroundStyle(palette.ink)
                    .focused($focus, equals: .hex)
                    .onChange(of: hexDraft) { _, text in
                        guard focus == .hex else { return }
                        invalid = false
                        let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if token.utf8.count == (token.hasPrefix("#") ? 7 : 6), let actual = HomeColorRGB.parseHex(text) {
                            apply(actual, preserveDraft: true)
                        }
                    }
                    .onSubmit { if commitHex() { focus = nil } }
                    .onExitCommand { close() }
                    .accessibilityLabel(AerL10n.string("Original HEX color"))
                    .accessibilityHint(AerL10n.string("Enter three or six hexadecimal digits."))
                    .accessibilityIdentifier("aer-home-color-hex")
                    .inspectTabsLayout("home-color-hex")
            }
            .font(.system(size: 12, weight: .semibold, design: .monospaced))
            .padding(.horizontal, 7)
            .frame(minWidth: 76, maxWidth: .infinity)
            .frame(height: 32)
            .background(palette.canvas, in: RoundedRectangle(cornerRadius: 9))
            .overlay {
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(invalid ? Color.red : focus == .hex ? palette.accent : palette.rule, lineWidth: 1)
                    .allowsHitTesting(false)
                if invalid {
                    Color.clear
                        .allowsHitTesting(false)
                        .inspectTabsLayout("home-color-invalid")
                        .accessibilityHidden(true)
                }
            }
            .help(invalid ? AerL10n.string("Enter three or six hexadecimal digits.") : AerL10n.string("Original HEX color"))

            HStack(spacing: 6) {
                ForEach(Array(Self.swatches.enumerated()), id: \.offset) { index, rgb in
                    let selected = original == rgb
                    Button {
                        focus = nil
                        apply(rgb)
                        commit()
                    } label: {
                        Circle().fill(Color(hex: rgb))
                            .overlay { Circle().strokeBorder(.black.opacity(0.13), lineWidth: 1) }
                            .frame(width: 20, height: 20)
                            .overlay { if selected { Circle().strokeBorder(Color(hex: rgb), lineWidth: 1.5).padding(-3) } }
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("#\(Self.hex(rgb))")
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("aer-home-color-swatch-\(index)")
                    .inspectTabsLayout("home-color-swatch-\(index)")
                }
            }
        }
    }

    private func commitHex() -> Bool {
        guard let color = HomeColorRGB.parseHex(hexDraft) else { invalid = true; return false }
        apply(color)
        commit()
        return true
    }

    private func apply(_ color: UInt32, preserveDraft: Bool = false) {
        invalid = false
        move(to: PickerHSV(color, retaining: hsv.hue), animate: true)
        if original != color { original = color }
        if !preserveDraft { hexDraft = Self.hex(color) }
    }

    private func setPointer(_ point: CGPoint, in size: CGSize, input: Input, animate: Bool) {
        guard size.width > 0, size.height > 0 else { return }
        var next = hsv
        let x = HomeColorRGB.unit(point.x / size.width)
        if input == .plane {
            next.saturation = x
            next.value = HomeColorRGB.unit(1 - point.y / size.height)
        } else {
            next.hue = min(0.9997, x)
        }
        set(next, animate: animate)
    }

    private func move(to next: PickerHSV, animate: Bool) {
        guard next != hsv else { return }
        if animate, let spring = moveSpring { withAnimation(spring) { hsv = next } }
        else {
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) { hsv = next }
        }
    }

    private func set(_ next: PickerHSV, animate: Bool) {
        move(to: next, animate: animate)
        invalid = false
        let color = next.rgb.hex
        if color != original { original = color }
        hexDraft = Self.hex(color)
    }

    private func keyboard(_ press: KeyPress, input: Input) -> KeyPress.Result {
        let step = press.modifiers.contains(.shift) ? 0.10 : 0.01
        switch press.key {
        case .leftArrow: adjust(input: input, x: -step, y: 0)
        case .rightArrow: adjust(input: input, x: step, y: 0)
        case .upArrow: adjust(input: input, x: 0, y: step)
        case .downArrow: adjust(input: input, x: 0, y: -step)
        case .home: adjust(input: input, x: -1, y: -1)
        case .end: adjust(input: input, x: 1, y: 1)
        default: return .ignored
        }
        return .handled
    }

    private func adjust(input: Input, x: Double, y: Double) {
        var next = hsv
        if input == .plane {
            next.saturation = HomeColorRGB.unit(next.saturation + x)
            next.value = HomeColorRGB.unit(next.value + y)
        } else {
            let step = abs(x + y) >= 1 ? x + y : (x + y) * 100 / 360
            next.hue = min(0.9997, HomeColorRGB.unit(next.hue + step))
        }
        set(next, animate: true)
        commit()
    }
}
