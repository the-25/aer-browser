import AVKit
import SwiftUI

@MainActor
struct SetupGuideView: View {
    let openSettings: () -> Void
    let dismiss: () -> Void
    @Environment(\.displayScale) private var displayScale
    @State private var player: AVPlayer?
    @State private var poster: CGImage?

    private static let videoURL = Bundle.main.url(forResource: "setup-guide", withExtension: "mp4")

    private var videoAspectRatio: CGFloat {
        guard let poster else { return 16 / 10 }
        return CGFloat(poster.width) / CGFloat(poster.height)
    }

    private var videoWidth: CGFloat {
        guard let screen = NSScreen.main else { return 800 }
        let available = screen.visibleFrame.size
        return max(360, min(852, available.width - 96, (available.height - 224) * videoAspectRatio))
    }

    private var videoHeight: CGFloat { videoWidth / videoAspectRatio }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(AerL10n.string("Make aer. yours"))
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Text(AerL10n.string(Self.videoURL == nil
                ? "We recommend taking a moment to set up your tabs, toolbar and new tab page."
                : "We strongly recommend watching this short video and exploring Settings to make aer. work the way you like."))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let url = Self.videoURL {
                ZStack {
                    if let player {
                        SetupGuidePlayer(player: player)
                    } else {
                        Button {
                            player = AVPlayer(url: url)
                            player?.play()
                        } label: {
                            ZStack {
                                Rectangle().fill(.quaternary)
                                if let poster {
                                    Image(decorative: poster, scale: 1)
                                        .resizable()
                                        .scaledToFit()
                                }
                                Label(AerL10n.string("Watch setup guide"), systemImage: "play.fill")
                                    .font(.headline)
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 10)
                                    .foregroundStyle(.white)
                                    .background(.black.opacity(0.76), in: Capsule())
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .frame(width: videoWidth, height: videoHeight)
                // Cover the subpixel gap left by AVKit at the edges of the inline video.
                .frame(height: videoHeight - 4 / displayScale)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .task {
                    let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                    generator.appliesPreferredTrackTransform = true
                    poster = try? await generator.image(at: .zero).image
                }
            }

            HStack {
                Spacer()
                Button(AerL10n.string("Later"), action: dismiss)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("aer-setup-guide-later")
                Button(AerL10n.string("Open settings"), action: openSettings)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("aer-setup-guide-settings")
            }
        }
        .padding(24)
        .frame(width: Self.videoURL == nil ? 450 : videoWidth + 48)
        .onDisappear { player?.pause() }
    }
}

private struct SetupGuidePlayer: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = true
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        view.player = player
    }
}

/// A compact first-run flow. Import stays mounted while moving between steps,
/// so a preview or in-flight import is never recreated by a visual transition.
@MainActor
struct WelcomeView<ImportContent: View>: View {
    @Binding var preferences: Preferences
    let palette: AerPalette
    let importContent: ImportContent
    let finishing: Bool
    let completionError: String?
    let busy: Bool
    let importCompleted: Bool
    let animatesEntrance: Bool
    let finish: () -> Void
    let dismiss: (() -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var step = WelcomeStep.welcome
    @State private var direction: CGFloat = 1
    @State private var entranceVisible = false
    @State private var entranceFinished = false
    @FocusState private var keyboardFocused: Bool

    init(preferences: Binding<Preferences>, palette: AerPalette,
         importContent: ImportContent, finishing: Bool, completionError: String?,
         busy: Bool = false, importCompleted: Bool = false, animatesEntrance: Bool = false,
         finish: @escaping () -> Void,
         dismiss: (() -> Void)? = nil) {
        _preferences = preferences
        self.palette = palette
        self.importContent = importContent
        self.finishing = finishing
        self.completionError = completionError
        self.busy = busy
        self.importCompleted = importCompleted
        self.animatesEntrance = animatesEntrance
        self.finish = finish
        self.dismiss = dismiss
    }

    private var unavailable: Bool { busy || finishing }
    private var entranceCanInteract: Bool { !animatesEntrance || entranceFinished }

    private var transition: AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .asymmetric(
            insertion: .opacity.combined(with: .offset(x: 12 * direction)),
            removal: .opacity.combined(with: .offset(x: -12 * direction))
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            ZStack {
                if step != .importData {
                    stageContent
                        .id(step)
                        .transition(transition)
                }
                BrowserImportStage(palette: palette) { importContent }
                    .opacity(step == .importData ? 1 : 0)
                    .offset(x: reduceMotion || step == .importData ? 0 : 12)
                    // The import view owns its own busy controls, including
                    // cancellation. Only finishing the whole flow blocks it.
                    .allowsHitTesting(step == .importData && !finishing)
                    .accessibilityHidden(step != .importData)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.vertical, 12)
            footer
        }
        .frame(maxWidth: 560)
        .padding(.horizontal, 28)
        .padding(.top, 20)
        .padding(.bottom, 22)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(palette.ink)
        .opacity(!animatesEntrance || entranceVisible ? 1 : 0)
        .allowsHitTesting(entranceCanInteract)
        .accessibilityHidden(!entranceCanInteract)
        .background(palette.canvas)
        .tint(palette.controlAccent)
        .animation(reduceMotion ? nil : .timingCurve(0.2, 0.7, 0.25, 1, duration: 0.24), value: step)
        .focusable(entranceCanInteract)
        .focusEffectDisabled()
        .focused($keyboardFocused)
        .onKeyPress(keys: [.return, .escape], phases: .down) { press in
            guard press.modifiers.intersection([.command, .control, .option, .shift]).isEmpty else { return .ignored }
            guard entranceCanInteract, !unavailable else { return .handled }
            switch press.key {
            case .return: advance()
            case .escape: dismiss?()
            default: return .ignored
            }
            return .handled
        }
        .onAppear { keyboardFocused = entranceCanInteract }
        .onChange(of: entranceCanInteract) { _, ready in
            if ready { keyboardFocused = true }
        }
        .onChange(of: step) { _, _ in keyboardFocused = true }
        .task(id: animatesEntrance) { await revealEntrance() }
        .onExitCommand {
            guard entranceCanInteract, !unavailable else { return }
            dismiss?()
        }
    }

    private func revealEntrance() async {
        guard animatesEntrance else {
            entranceVisible = true
            entranceFinished = true
            return
        }
        guard !entranceVisible else { return }
        do { try await Task.sleep(for: .milliseconds(180)) }
        catch { return }
        guard !Task.isCancelled else { return }
        withAnimation(.easeOut(duration: 0.38), completionCriteria: .logicallyComplete) {
            entranceVisible = true
        } completion: {
            entranceFinished = true
        }
    }

    private var header: some View {
        HStack {
            wordmark(size: 19)
                .opacity(step == .welcome ? 0 : 1)
                .accessibilityHidden(true)
                .frame(width: 120, alignment: .leading)
            Spacer()
            HStack(spacing: 6) {
                ForEach(WelcomeStep.allCases) { item in
                    Capsule()
                        .fill(item == step ? palette.accent : palette.rule)
                        .frame(width: item == step ? 22 : 6, height: 6)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(AerL10n.format("Step %d of %d: %@", step.rawValue + 1, WelcomeStep.allCases.count, step.title))
            Spacer()
            Group {
                if let dismiss {
                    Button(action: dismiss) {
                        AerIcon(.close).frame(width: 16, height: 16)
                            .foregroundStyle(palette.subtle)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(unavailable)
                    .accessibilityLabel(AerL10n.string("Close welcome"))
                } else {
                    Color.clear.frame(width: 28, height: 28)
                        .accessibilityHidden(true)
                }
            }
            .frame(width: 120, alignment: .trailing)
        }
        .frame(height: 32)
    }

    @ViewBuilder
    private var stageContent: some View {
        switch step {
        case .welcome:
            VStack(spacing: 22) {
                VStack(spacing: 0) {
                    HStack(spacing: 5) {
                        ForEach(0..<3) { _ in
                            Circle().fill(palette.subtle.opacity(0.25)).frame(width: 5, height: 5)
                        }
                        Spacer()
                    }
                    .padding(14)
                    Spacer(minLength: 0)
                    wordmark(size: 66)
                        .accessibilityLabel("aer")
                    RoundedRectangle(cornerRadius: 7)
                        .fill(palette.floating)
                        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(palette.rule, lineWidth: 1))
                        .frame(width: 180, height: 26)
                        .padding(.top, 8)
                    Spacer(minLength: 0)
                }
                .frame(width: 300, height: 170)
                .background(palette.shade, in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(palette.rule, lineWidth: 1))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("aer")
                VStack(spacing: 10) {
                    Text(AerL10n.string("Make room for the web."))
                        .font(.system(size: 25, weight: .medium))
                    Text(AerL10n.string("A quiet browser, shaped around you.\nYour history and settings stay on this Mac."))
                        .font(.system(size: 13))
                        .foregroundStyle(palette.subtle)
                        .multilineTextAlignment(.center)
                        .lineSpacing(4)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .search:
            VStack(alignment: .leading, spacing: 18) {
                heading("Find your next thing.", detail: "Choose where your searches go. You can change this any time.")
                VStack(spacing: 9) {
                    ForEach(SearchEngine.allCases) { engine in
                        engineOption(engine.displayName, domain: engine.domain, value: engine.rawValue)
                    }
                }
            }
            .disabled(unavailable)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .importData:
            EmptyView()
        }
    }

    private var footer: some View {
        VStack(spacing: 10) {
            if let completionError {
                Text(AerL10n.string(completionError))
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 16) {
                languageChooser
                Spacer(minLength: 12)
                if step == .welcome, dismiss == nil {
                    Button(action: finish) {
                        HStack(spacing: 6) {
                            if finishing { ProgressView().controlSize(.small) }
                            Text(AerL10n.string("Skip setup"))
                                .font(.system(size: 13, weight: .medium))
                        }
                        .frame(minHeight: 38)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("aer-welcome-skip-setup")
                } else if step != .welcome {
                    Button {
                        move(to: WelcomeStep(rawValue: step.rawValue - 1) ?? .welcome)
                    } label: {
                        HStack(spacing: 6) {
                            AerIcon(.chevronLeft).frame(width: 13, height: 13)
                            Text(AerL10n.string("Back")).font(.system(size: 13, weight: .medium))
                        }
                        .foregroundStyle(palette.subtle)
                        .frame(height: 38)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("aer-welcome-back")
                }
                Button(action: advance) {
                    HStack(spacing: 8) {
                        if step == .importData && finishing {
                            ProgressView().controlSize(.small)
                                .tint(.white)
                        }
                        Text(AerL10n.string(primaryTitle)).font(.system(size: 13, weight: .medium))
                        if step != .importData {
                            AerIcon(.forward).frame(width: 14, height: 14)
                        }
                    }
                    .foregroundStyle(.white)
                    .frame(minWidth: 120, minHeight: 38)
                    .padding(.horizontal, 16)
                    .background(palette.controlAccent, in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("aer-welcome-continue")
            }
            .disabled(unavailable)
        }
    }

    private var primaryTitle: String {
        switch step {
        case .welcome: return "Get started"
        case .search: return "Continue"
        case .importData:
            if finishing { return "Getting ready…" }
            if completionError != nil { return "Try again" }
            return importCompleted ? "Start browsing" : "Skip for now"
        }
    }

    private func wordmark(size: CGFloat) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            Text("aer").tracking(-size * 0.055)
            Text(".").foregroundStyle(palette.accent)
        }
        .font(.system(size: size, weight: .regular))
        .fixedSize()
    }

    private func heading(_ title: String, detail: String, size: CGFloat = 27, detailSize: CGFloat = 13) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(AerL10n.string(title)).font(.system(size: size, weight: .medium))
            Text(AerL10n.string(detail)).font(.system(size: detailSize)).foregroundStyle(palette.subtle)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func engineOption(_ title: String, domain: String, value: String) -> some View {
        let selected = preferences.searchEngine == value
        return Button {
            var next = preferences
            next.searchEngine = value
            preferences = next
        } label: {
            HStack(spacing: 12) {
                AerIcon(.search).frame(width: 17, height: 17)
                    .foregroundStyle(selected ? palette.accent : palette.subtle)
                Text(AerL10n.string(title)).font(.system(size: 14, weight: .medium))
                Spacer(minLength: 8)
                Text(domain).font(.system(size: 11)).foregroundStyle(palette.subtle)
                AerIcon(.check).frame(width: 15, height: 15)
                    .foregroundStyle(palette.accent).opacity(selected ? 1 : 0)
            }
            .padding(.horizontal, 17)
            .frame(height: 48)
            .background(selected ? palette.accent.opacity(0.06) : palette.floating,
                        in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(selected ? palette.accent.opacity(0.65) : palette.rule, lineWidth: 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(AerL10n.string(title))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var languageChooser: some View {
        HStack(spacing: 7) {
            AerIcon(.globe).frame(width: 15, height: 15)
                .accessibilityHidden(true)
            Picker(AerL10n.string("Language"), selection: languageBinding) {
                Text("English").tag("en")
                Text("Русский").tag("ru")
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .menuStyle(.borderlessButton)
            .controlSize(.small)
            .font(.system(size: 12, weight: .medium))
            .frame(width: 98)
            .accessibilityIdentifier("aer-welcome-language")
        }
        .foregroundStyle(palette.subtle)
        .padding(.horizontal, 11)
        .frame(height: 32)
        .background(palette.floating, in: Capsule())
        .overlay { Capsule().strokeBorder(palette.rule, lineWidth: 1) }
        .help(AerL10n.string("Change language"))
    }

    private var languageBinding: Binding<String> {
        Binding(get: { preferences.language }, set: {
            guard !unavailable else { return }
            var value = preferences
            value.language = $0
            preferences = value
        })
    }

    private func advance() {
        guard !unavailable else { return }
        if step == .importData { finish() }
        else { move(to: WelcomeStep(rawValue: step.rawValue + 1) ?? .importData) }
    }

    private func move(to next: WelcomeStep) {
        guard !unavailable else { return }
        direction = next.rawValue > step.rawValue ? 1 : -1
        step = next
    }
}

@MainActor
struct BrowserImportStage<Content: View>: View {
    let palette: AerPalette
    @ViewBuilder let content: () -> Content

    var body: some View {
        GeometryReader { viewport in
            ScrollView {
                VStack(spacing: 14) {
                    VStack(spacing: 8) {
                        Text(AerL10n.string("Bring your web."))
                            .font(.system(size: 24, weight: .medium))
                            .accessibilityAddTraits(.isHeader)
                        Text(AerL10n.string("Choose a browser to import bookmarks, history and available tabs."))
                            .font(.system(size: 12))
                            .foregroundStyle(palette.subtle)
                    }
                    .multilineTextAlignment(.center)
                    content().fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: 400)
                .frame(maxWidth: .infinity)
                .frame(minHeight: viewport.size.height)
            }
        }
    }
}

private enum WelcomeStep: Int, CaseIterable, Identifiable {
    case welcome, search, importData
    var id: Int { rawValue }
    var title: String {
        switch self {
        case .welcome: return AerL10n.string("Welcome")
        case .search: return AerL10n.string("Search")
        case .importData: return AerL10n.string("Import")
        }
    }
}
