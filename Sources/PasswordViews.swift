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
                .glassEffect(.regular.tint(palette.floating.opacity(0.82 * (1 - fillStyle.glassStrength))), in: shape)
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

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(AerL10n.string("Saved logins"))
                    .font(.system(size: 20, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button(AerL10n.string("Close")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            Text(AerL10n.string("Saved securely in your Mac’s Keychain."))
                .font(.system(size: 12)).foregroundStyle(palette.subtle)
            TextField(AerL10n.string("Search by site or username"), text: $query)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("aer-passwords-search")
            ScrollView {
                accountsList
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(20)
        .frame(width: 440, height: 360)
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

    private var accountsList: some View {
        let accounts = matchingAccounts
        return LazyVStack(alignment: .leading, spacing: 0) {
            if manager.accountsLoading { ProgressView().controlSize(.small) }
            if let error = manager.accountsError {
                Text(AerL10n.string(error)).font(.system(size: 12)).foregroundStyle(palette.subtle)
                Button(AerL10n.string("Try again")) { Task { await manager.reloadAccounts() } }
                    .disabled(manager.accountsLoading).accessibilityIdentifier("aer-passwords-retry")
            } else if accounts.isEmpty && !manager.accountsLoading {
                Text(AerL10n.string(manager.accounts.isEmpty ? "No saved logins" : "No matching logins"))
                    .font(.system(size: 13)).foregroundStyle(palette.subtle)
                    .accessibilityIdentifier("aer-passwords-empty")
            }
            ForEach(accounts) { account in
                HStack(spacing: 16) {
                    Image(systemName: "key").foregroundStyle(palette.subtle).frame(width: 20)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(account.origin.value).font(.system(size: 13, weight: .medium))
                            .lineLimit(1).truncationMode(.middle)
                        Text(account.username).font(.system(size: 12)).foregroundStyle(palette.subtle).lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    Button {
                        pendingRemoval = account
                        confirmingRemoval = true
                    } label: {
                        Image(systemName: "trash").font(.system(size: 12)).frame(width: 28, height: 28)
                    }
                    .buttonStyle(.plain).disabled(manager.accountsLoading)
                    .accessibilityLabel(AerL10n.format("Remove login for %@", account.username))
                    .accessibilityIdentifier("aer-password-remove")
                }
                .padding(.vertical, 8)
                Rectangle().fill(palette.rule).frame(height: 1).accessibilityHidden(true)
            }
        }
    }
}
