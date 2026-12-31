import SwiftUI
import Darwin

@MainActor
struct PasswordPromptView: View {
    struct FillStyle {
        let glassStrength: Double
        let animates: Bool
        let requiresConfirmation: Bool
    }

    @ObservedObject var manager: PasswordManager
    let palette: AerPalette
    let fillStyle: FillStyle

    var body: some View {
        Group {
            if let prompt = manager.savePrompt {
                card {
                    heading("Save password?", origin: prompt.origin.value)
                    Text(prompt.username).font(.system(size: 13)).lineLimit(1)
                    feedback
                    HStack(spacing: 12) {
                        Button(AerL10n.string("Not now"), action: manager.dismiss)
                            .accessibilityIdentifier("aer-password-cancel")
                        Spacer(minLength: 8)
                        if manager.busy { ProgressView().controlSize(.small) }
                        Button(AerL10n.string("Save")) { Task { await manager.save() } }
                            .buttonStyle(.borderedProminent).tint(palette.controlAccent)
                            .accessibilityIdentifier("aer-password-save")
                    }
                    .disabled(manager.busy)
                    if manager.canExcludeCurrentOrigin {
                        Button(AerL10n.string("Never ask for this site"), action: manager.neverSave)
                            .buttonStyle(.link)
                            .font(.system(size: 12))
                            .disabled(manager.busy)
                            .accessibilityIdentifier("aer-password-never-save")
                    }
                }
            } else if let offer = manager.fillOffer {
                let origin = offer.target.context.origin
                let single = offer.accounts.count == 1
                card(isFill: true) {
                    HStack(spacing: 8) {
                        Image(systemName: "key.fill")
                            .font(.system(size: 11, weight: .medium))
                            .frame(width: 22, height: 22)
                            .background(palette.accent.opacity(0.10), in: Circle())
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(AerL10n.string(single ? "Saved login" : "Saved logins"))
                                .font(.system(size: 13, weight: .medium))
                            if !single { siteLabel(origin) }
                        }
                        Spacer(minLength: 0)
                        Button(action: manager.dismiss) {
                            Image(systemName: "xmark").font(.system(size: 10, weight: .medium))
                                .foregroundStyle(palette.subtle).frame(width: 22, height: 22)
                        }
                        .buttonStyle(.plain).disabled(manager.busy)
                        .accessibilityLabel(AerText.close)
                        .accessibilityIdentifier("aer-password-dismiss")
                    }
                    ForEach(Array(offer.accounts.enumerated()), id: \.element.id) { index, account in
                        Button { Task { await manager.choose(account) } } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "person.crop.circle").font(.system(size: single ? 19 : 15))
                                    .foregroundStyle(palette.subtle).accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: account.username).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                                    if single { siteLabel(origin) }
                                }
                                Spacer(minLength: 0)
                                if manager.busy {
                                    ProgressView().controlSize(.mini)
                                } else if fillStyle.requiresConfirmation {
                                    Image(systemName: "lock.fill").font(.system(size: 10)).foregroundStyle(palette.subtle)
                                        .accessibilityLabel(AerL10n.string("Confirm password autofill"))
                                        .inspectTabsLayout("login-lock")
                                } else {
                                    Image(systemName: "arrow.turn.down.left").font(.system(size: 10)).foregroundStyle(palette.subtle)
                                }
                            }
                            .font(.system(size: 13)).padding(.vertical, 8).padding(.horizontal, 9)
                            .background(palette.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).disabled(manager.busy)
                        .help(Text(verbatim: origin.value))
                        .accessibilityHint(Text(verbatim: origin.value))
                        .accessibilityIdentifier("aer-password-fill-\(index)")
                    }
                    feedback
                }
                .inspectTabsLayout("login-picker")
                .modifier(LoginPickerEntrance(animated: fillStyle.animates))
                .id(offer.id)
                .transition(.identity)
            }
        }
    }

    // Presentation only. Never shorten a hostname to a guessed registrable domain.
    static func siteName(_ origin: PasswordOrigin) -> String {
        guard let host = URL(string: origin.value)?.host else { return origin.value }
        var address = in_addr()
        let loopback = host.withCString { inet_pton(AF_INET, $0, &address) == 1 } && address.s_addr.bigEndian >> 24 == 127
        if loopback || ["localhost", "localhost.", "[::1]", "::1"].contains(host) {
            return AerL10n.string("Local page")
        }
        return host
    }

    private func siteLabel(_ origin: PasswordOrigin) -> some View {
        Text(verbatim: Self.siteName(origin))
            .font(.system(size: 11)).foregroundStyle(palette.subtle)
            .lineLimit(1).truncationMode(.middle)
            .help(Text(verbatim: origin.value))
            .inspectTabsLayout("login-site")
    }

    private func heading(_ title: String, origin: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(AerL10n.string(title), systemImage: "key")
                .font(.system(size: 13, weight: .medium))
            Text(origin).font(.system(size: 11)).foregroundStyle(palette.subtle).lineLimit(1)
        }
    }

    @ViewBuilder private var feedback: some View {
        if let error = manager.error {
            Text(AerL10n.string(error)).font(.system(size: 11)).foregroundStyle(palette.subtle)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("aer-password-error")
        }
    }

    @ViewBuilder private func surface(isFill: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12)
        if !isFill || fillStyle.glassStrength <= 0 {
            shape.fill(palette.floating)
                .overlay { shape.strokeBorder(palette.rule, lineWidth: 1) }
        } else if #available(macOS 26.0, *) {
            // Keep a light veil behind the text even over high-contrast web content.
            shape.fill(palette.floating.opacity(0.28))
                .modifier(AerGlassTint(shape: shape, color: palette.floating, opacity: 0.82 * (1 - fillStyle.glassStrength)))
                .overlay { shape.strokeBorder(palette.rule.opacity(0.55), lineWidth: 0.5) }
                .inspectTabsLayout("login-glass")
        } else {
            shape.fill(.regularMaterial)
                .overlay { shape.fill(palette.floating.opacity(1 - fillStyle.glassStrength)) }
                .overlay { shape.strokeBorder(palette.rule.opacity(0.75), lineWidth: 1) }
        }
    }

    private func card<Content: View>(isFill: Bool = false, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: isFill ? 8 : 12, content: content)
            .padding(isFill ? 12 : 16).frame(width: 300, alignment: .leading)
            .foregroundStyle(palette.ink)
            .background { surface(isFill: isFill) }
            .shadow(color: .black.opacity(0.10), radius: 16, y: 5)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("aer-password-prompt")
    }
}

// Only animate insertion. A dismissed or superseded offer must not linger.
private struct LoginPickerEntrance: ViewModifier {
    let animated: Bool
    @State private var visible = false

    func body(content: Content) -> some View {
        content
            .opacity(animated && !visible ? 0 : 1)
            .onAppear {
                withAnimation(AerControlMotion.panel(reduceMotion: !animated)) { visible = true }
            }
    }
}

@MainActor
struct SettingsPasswordsView: View {
    @ObservedObject var manager: PasswordManager
    let palette: AerPalette
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var pendingRemoval: SavedPasswordMetadata?
    @State private var confirmingRemoval = false

    private var matchingAccounts: [SavedPasswordMetadata] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return manager.accounts }
        return manager.accounts.filter {
            $0.origin.value.localizedStandardContains(term) || $0.username.localizedStandardContains(term)
        }
    }

    @State private var selection: SavedPasswordID?

    var body: some View {
        let accounts = matchingAccounts
        let selected = accounts.first(where: { $0.id == selection }) ?? accounts.first
        return VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "key.fill")
                    .font(.system(size: 18)).frame(width: 40, height: 40)
                    .background(palette.ink.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(AerL10n.string("Saved logins"))
                        .font(.system(size: 19, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    #if AER_BUILD_PREVIEW
                    Text(AerL10n.string("Preview logins are kept only for this session."))
                        .font(.system(size: 12)).foregroundStyle(palette.subtle)
                    #else
                    Text(AerL10n.string("Saved securely in your Mac’s Keychain."))
                        .font(.system(size: 12)).foregroundStyle(palette.subtle)
                    #endif
                }
                Spacer()
                Button(AerL10n.string("Close")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").accessibilityHidden(true)
                TextField(AerL10n.string("Search by site or username"), text: $query)
                    .textFieldStyle(.plain)
                    .foregroundStyle(palette.ink)
                    .accessibilityIdentifier("aer-passwords-search")
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel(AerL10n.string("Clear search"))
                }
                Text(verbatim: String(accounts.count)).monospacedDigit()
            }
            .padding(.horizontal, 12).frame(height: 34)
            .foregroundStyle(palette.subtle)
            .background(palette.ink.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
            Group {
                if manager.accountsLoading {
                    ProgressView().controlSize(.small)
                } else if let error = manager.accountsError {
                    VStack(spacing: 10) {
                        Text(AerL10n.string(error)).font(.system(size: 12)).foregroundStyle(palette.subtle)
                        Button(AerL10n.string("Try again")) { Task { await manager.reloadAccounts() } }
                            .accessibilityIdentifier("aer-passwords-retry")
                    }
                } else if let selected {
                    HStack(spacing: 0) {
                        ScrollView {
                            LazyVStack(spacing: 3) {
                                ForEach(accounts) { account in
                                    row(account, selected: selected.id == account.id)
                                }
                            }
                            .padding(6)
                        }
                        .frame(width: 222)
                        Divider()
                        SavedLoginDetail(manager: manager, account: selected, palette: palette) {
                            pendingRemoval = selected
                            confirmingRemoval = true
                        }
                        .id(selected.id)
                    }
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: manager.accounts.isEmpty ? "lock.shield" : "magnifyingglass")
                            .font(.system(size: 28)).foregroundStyle(palette.subtle).accessibilityHidden(true)
                        Text(AerL10n.string(manager.accounts.isEmpty ? "No saved logins" : "No matching logins"))
                            .font(.system(size: 14, weight: .medium))
                            .accessibilityIdentifier("aer-passwords-empty")
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(palette.floating.opacity(0.8), in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(palette.rule.opacity(0.6)))
        }
        .padding(20)
        .frame(width: 624, height: 442)
        .foregroundStyle(palette.ink)
        .task { await manager.reloadAccounts() }
        .alert(AerL10n.string("Remove saved login?"), isPresented: $confirmingRemoval, presenting: pendingRemoval) { account in
            Button(AerL10n.string("Remove"), role: .destructive) {
                Task { await manager.delete(account) }
                pendingRemoval = nil
            }
            Button(AerL10n.string("Cancel"), role: .cancel) { pendingRemoval = nil }
        } message: { account in
            Text(AerL10n.format("%@ on %@", account.username, account.origin.value))
        }
    }

    private func row(_ account: SavedPasswordMetadata, selected: Bool) -> some View {
        let host = URL(string: account.origin.value)?.host ?? account.origin.value
        return Button { selection = account.id } label: {
            HStack(spacing: 9) {
                Text(verbatim: String(host.prefix(1)).uppercased())
                    .font(.system(size: 14, weight: .semibold)).frame(width: 28, height: 28)
                    .background(palette.ink.opacity(0.065), in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: host).font(.system(size: 13, weight: .medium)).truncationMode(.middle)
                    Text(verbatim: account.username.isEmpty ? AerL10n.string("No username") : account.username)
                        .font(.system(size: 12)).foregroundStyle(palette.subtle)
                }
                .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(9)
            .background(palette.ink.opacity(selected ? 0.09 : 0), in: RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

@MainActor
private struct SavedLoginDetail: View {
    @ObservedObject var manager: PasswordManager
    let account: SavedPasswordMetadata
    let palette: AerPalette
    let remove: () -> Void
    @State private var secret: String?
    @State private var request: Task<Void, Never>?
    @State private var failed = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                field("Website", account.origin.value)
                field("Username", account.username.isEmpty ? AerL10n.string("No username") : account.username)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(AerL10n.string("Password")).font(.system(size: 12)).foregroundStyle(palette.subtle)
                        Spacer()
                        if request != nil && secret == nil { ProgressView().controlSize(.mini) }
                        Button {
                            if secret != nil { hide() } else { reveal() }
                        } label: {
                            Label(AerL10n.string(secret == nil ? "Show password" : "Hide password"),
                                  systemImage: secret == nil ? "eye" : "eye.slash")
                        }
                        .controlSize(.small)
                        .disabled(secret == nil && (manager.busy || request != nil))
                        .accessibilityIdentifier("aer-password-reveal")
                    }
                    Text(verbatim: secret ?? "••••••••••")
                        .font(.system(size: 14, design: .monospaced))
                        .fixedSize(horizontal: false, vertical: true)
                        .privacySensitive()
                        .accessibilityHidden(true)
                    Text(AerL10n.string(failed ? "Password not shown. Try again." :
                                            "Passwords hide after 15 seconds or when you leave this window."))
                        .font(.system(size: 11)).foregroundStyle(palette.subtle)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Divider()
                Button(role: .destructive) {
                    hide()
                    remove()
                } label: {
                    Label(AerL10n.string("Remove"), systemImage: "trash")
                }
                .controlSize(.small)
                .accessibilityLabel(AerL10n.format("Remove login for %@", account.username))
                .accessibilityIdentifier("aer-password-remove")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
        }
        .onDisappear { hide() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            if secret != nil { hide() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in
            if secret != nil { hide() }
        }
    }

    private func field(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(AerL10n.string(title)).font(.system(size: 12)).foregroundStyle(palette.subtle)
            Text(verbatim: value).font(.system(size: 13, weight: .medium)).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func hide() {
        request?.cancel()
        request = nil
        secret = nil
        failed = false
    }

    private func reveal() {
        guard let window = NSApp.keyWindow, request == nil else { return }
        failed = false
        request = Task { @MainActor [weak window] in
            let result = await manager.revealPassword(for: account) {
                NSApp.isActive && window?.isKeyWindow == true && window?.isVisible == true
            }
            guard !Task.isCancelled else { return }
            guard let result, NSApp.isActive, window?.isKeyWindow == true else {
                request = nil
                failed = true
                return
            }
            secret = result
            try? await Task.sleep(for: .seconds(15))
            if !Task.isCancelled { hide() }
        }
    }
}
