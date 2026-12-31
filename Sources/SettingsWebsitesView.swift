import SwiftUI
import WebKit

struct WebsiteDataPage<Record> {
    let items: ArraySlice<Record>
    let total: Int
    let index: Int

    init(_ records: [Record], query: String, page: Int, name: KeyPath<Record, String>) {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = term.isEmpty ? records : records.filter { $0[keyPath: name].localizedCaseInsensitiveContains(term) }
        let size = 5
        total = matches.count
        index = min(max(0, page), max(0, total - 1) / size)
        let start = index * size
        items = matches[start..<min(start + size, total)]
    }
}

@MainActor
struct SettingsWebsitesView: View {
    @ObservedObject var model: BrowserModel
    let palette: AerPalette
    @State private var selectedOrigin = ""
    @State private var records: [WKWebsiteDataRecord] = []
    @State private var dataQuery = ""
    @State private var dataPage = 0
    @State private var loading = false
    @State private var clearing = false
    @State private var recordToClear: WKWebsiteDataRecord?
    @State private var confirmsClear = false
    @State private var refreshID = UUID()

    private var origin: String {
        let origins = model.websiteOrigins
        if origins.contains(selectedOrigin) { return selectedOrigin }
        if let active = SiteOrigin.key(URL(string: model.activePage?.url ?? "")), origins.contains(active) { return active }
        return origins.first ?? ""
    }

    private var disabled: Bool { !model.canManageWebsites || clearing }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            SettingsGroup("Content blocking", palette: palette) {
                contentBlocking.padding(.horizontal, 14)
            }
            .id("content-blocking")
            SettingsGroup("Site permissions", palette: palette) {
                VStack(alignment: .leading, spacing: 0) {
                    permissions
                    rule
                    HStack(spacing: 6) {
                        Text(AerL10n.string("Location")).font(.system(size: 14))
                        SettingsInfoButton(detail: AerL10n.string("Manage location access in System Settings → Privacy & Security → Location Services."))
                            .accessibilityIdentifier("aer-settings-location-guidance")
                        Spacer()
                        Text(AerL10n.string("System Settings")).font(.system(size: 13)).foregroundStyle(palette.subtle)
                    }
                    .frame(minHeight: 44)
                    .id("location")
                    if let error = model.permissionSaveError {
                        HStack(alignment: .top, spacing: 14) {
                            Text(error)
                                .font(.system(size: 11))
                                .foregroundStyle(palette.subtle)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                            if model.hasUnsavedSitePermissions {
                                Button(AerL10n.string("Try again"), action: model.retrySitePermissionSaving)
                                    .disabled(disabled)
                                    .accessibilityIdentifier("aer-settings-permissions-retry")
                            }
                        }
                        .padding(.bottom, 12)
                    }
                }
                .padding(.horizontal, 14)
            }
            .id("site-permissions")
            SettingsGroup("Website data", palette: palette) {
                websiteData.padding(14)
            }
            .id("website-data")
        }
        .task(id: refreshID) { await loadRecords() }
        .alert(AerL10n.string("Clear website data?"), isPresented: $confirmsClear, presenting: recordToClear) { record in
            Button(AerL10n.string("Clear"), role: .destructive) {
                Task { await clear(record) }
            }
            Button(AerL10n.string("Cancel"), role: .cancel) { recordToClear = nil }
        } message: { record in
            Text(AerL10n.format("Remove cookies, cache and stored data for %@ and its subdomains? You may be signed out. Open pages may need to be reloaded.", record.displayName))
        }
    }

    private var contentBlocking: some View {
        VStack(alignment: .leading, spacing: 0) {
            settingRow(AerL10n.string("Block ads and trackers"),
                       detail: AerL10n.string("Filters known ad and tracking services. Reload open pages to apply changes.")) {
                Toggle(AerL10n.string("Block ads and trackers"), isOn: Binding(get: {
                    model.preferences.blockAds
                }, set: { enabled in
                    guard model.canChangeContentBlocking else { return }
                    model.setContentBlockingEnabled(enabled)
                }))
                .labelsHidden()
                .disabled(!model.canChangeContentBlocking)
                .accessibilityIdentifier("aer-settings-content-blocking-enabled")
            }
            if model.isPrivate {
                Text(AerL10n.string("Changes apply to this private window."))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.subtle)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 12)
            }
            if let error = model.contentBlockingError {
                HStack(alignment: .top, spacing: 14) {
                    Text(error)
                        .font(.system(size: 11))
                        .foregroundStyle(palette.subtle)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button(AerL10n.string("Try again"), action: model.retryContentBlocking)
                        .controlSize(.small)
                        .disabled(!model.canChangeContentBlocking)
                        .accessibilityIdentifier("aer-settings-content-blocking-retry")
                }
                .padding(.bottom, 12)
            }
        }
    }

    private var permissions: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.websiteOrigins.isEmpty {
                Text(AerL10n.string("Open a website to manage its permissions."))
                    .font(.system(size: 13))
                    .foregroundStyle(palette.subtle)
                    .padding(.vertical, 14)
            } else {
                let guidance = AerL10n.string("macOS privacy settings still apply to the camera and microphone.") + " " +
                    AerL10n.string("Reload pages after changing permissions.")
                settingRow(AerL10n.string("Website"), detail: guidance) {
                    Picker(AerL10n.string("Website"), selection: Binding(get: { origin }, set: { selectedOrigin = $0 })) {
                        ForEach(model.websiteOrigins, id: \.self) { value in
                            Text(value).tag(value)
                        }
                    }
                    .labelsHidden()
                    .buttonStyle(.borderless)
                    .tint(palette.ink)
                    .frame(maxWidth: 330, alignment: .trailing)
                    .accessibilityIdentifier("aer-settings-website-origin")
                }
                rule
                settingRow(AerL10n.string("Block ads and trackers on this site")) {
                    Toggle(AerL10n.string("Block ads and trackers on this site"), isOn: Binding(get: {
                        model.isContentBlockingEnabled(forOrigin: origin)
                    }, set: { enabled in
                        guard model.canChangeContentBlocking, model.preferences.blockAds, !origin.isEmpty else { return }
                        model.setContentBlockingEnabled(enabled, forOrigin: origin)
                    }))
                    .labelsHidden()
                    .disabled(!model.canChangeContentBlocking || !model.preferences.blockAds)
                    .accessibilityIdentifier("aer-settings-website-content-blocking")
                }
                rule
                permissionRow(AerL10n.string("Camera"), keyPath: \.camera, identifier: "camera")
                rule
                permissionRow(AerL10n.string("Microphone"), keyPath: \.microphone, identifier: "microphone")
            }
        }
        .disabled(disabled)
    }

    private func permissionRow(_ title: String, keyPath: WritableKeyPath<SitePermissions, SitePermissionChoice>, identifier: String) -> some View {
        settingRow(title) {
            SitePermissionPicker(model: model, title: title, origin: origin, keyPath: keyPath)
                .buttonStyle(.borderless)
                .tint(palette.ink)
                .accessibilityIdentifier("aer-settings-website-\(identifier)")
        }
    }

    private var websiteData: some View {
        let page = WebsiteDataPage(records, query: dataQuery, page: dataPage, name: \.displayName)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(palette.subtle)
                    TextField(AerL10n.string("Search websites"), text: $dataQuery)
                        .textFieldStyle(.plain)
                        .accessibilityIdentifier("aer-settings-website-data-search")
                    if !dataQuery.isEmpty {
                        Button { dataQuery = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain)
                            .foregroundStyle(palette.subtle)
                            .accessibilityLabel(AerL10n.string("Clear search"))
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(palette.shade, in: Capsule())
                .onChange(of: dataQuery) { dataPage = 0 }
                SettingsInfoButton(detail: AerL10n.string(model.isPrivate ? "Only data from this private session is shown." : "Cookies, cache and storage saved by websites on this Mac."))
                Button { refreshID = UUID() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless)
                    .help(AerL10n.string("Refresh"))
                    .accessibilityLabel(AerL10n.string("Refresh"))
                    .disabled(disabled || loading)
                    .accessibilityIdentifier("aer-settings-website-data-refresh")
            }
            if loading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(AerL10n.string("Loading website data…"))
                        .font(.system(size: 12))
                        .foregroundStyle(palette.subtle)
                }
                .padding(.vertical, 16)
            } else if page.items.isEmpty {
                Text(AerL10n.string(records.isEmpty ? "No website data stored." : "No matches."))
                    .font(.system(size: 13))
                    .foregroundStyle(palette.subtle)
                    .padding(.vertical, 16)
            } else {
                VStack(spacing: 0) {
                    ForEach(page.items, id: \.self) { record in
                        HStack(spacing: 16) {
                            Text(record.displayName)
                                .font(.system(size: 13))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                            Spacer(minLength: 8)
                            Button(AerL10n.string("Clear…")) {
                                recordToClear = record
                                confirmsClear = true
                            }
                            .buttonStyle(.borderless)
                            .disabled(disabled || loading)
                            .accessibilityLabel(AerL10n.format("Clear data for %@", record.displayName))
                        }
                        .frame(minHeight: 34)
                        rule
                    }
                }
                if page.total > page.items.count {
                    HStack(spacing: 14) {
                        Spacer()
                        Text(AerL10n.format("%d–%d of %d", page.items.startIndex + 1, page.items.endIndex, page.total))
                            .font(.system(size: 12).monospacedDigit())
                            .foregroundStyle(palette.subtle)
                        Button { dataPage = page.index - 1 } label: { Image(systemName: "chevron.left") }
                            .disabled(page.index == 0)
                            .accessibilityLabel(AerL10n.string("Previous page"))
                        Button { dataPage = page.index + 1 } label: { Image(systemName: "chevron.right") }
                            .disabled(page.items.endIndex == page.total)
                            .accessibilityLabel(AerL10n.string("Next page"))
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
    }

    private func settingRow<Control: View>(_ title: String, detail: String? = nil, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 6) {
            Text(title).font(.system(size: 14))
            if let detail { SettingsInfoButton(detail: detail) }
            Spacer(minLength: 8)
            control()
        }
        .frame(minHeight: 44)
    }

    private var rule: some View {
        Rectangle().fill(palette.rule).frame(height: 1).accessibilityHidden(true)
    }

    private func loadRecords() async {
        guard model.canManageWebsites, !clearing else { return }
        loading = true
        let currentRefresh = refreshID
        let result = await model.websiteDataRecords()
        guard !Task.isCancelled, currentRefresh == refreshID else { return }
        records = result.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        loading = false
    }

    private func clear(_ record: WKWebsiteDataRecord) async {
        guard !disabled, !loading else { return }
        clearing = true
        recordToClear = nil
        await model.clearWebsiteData(for: record)
        clearing = false
        refreshID = UUID()
    }
}
