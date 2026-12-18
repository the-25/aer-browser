import SwiftUI
import WebKit

@MainActor
struct SettingsWebsitesView: View {
    @ObservedObject var model: BrowserModel
    let palette: AerPalette
    @State private var selectedOrigin = ""
    @State private var records: [WKWebsiteDataRecord] = []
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
                contentBlocking.padding(.horizontal, 14).padding(.bottom, 14)
            }
            .id("content-blocking")
            SettingsGroup("Site permissions", palette: palette) {
                VStack(alignment: .leading, spacing: 12) {
                    permissions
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
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 14)
            }
            .id("site-permissions")
            SettingsGroup("Location", palette: palette) {
                Text(AerL10n.string("Manage location access in System Settings → Privacy & Security → Location Services."))
                    .font(.system(size: 12))
                    .foregroundStyle(palette.subtle)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .accessibilityIdentifier("aer-settings-location-guidance")
            }
            .id("location")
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
            settingRow(AerL10n.string("Block ads and trackers")) {
                Toggle(AerL10n.string("Block ads and trackers"), isOn: Binding(get: {
                    model.preferences.blockAds
                }, set: { enabled in
                    guard model.canChangeContentBlocking else { return }
                    model.setContentBlockingEnabled(enabled)
                }))
                .toggleStyle(.switch)
                .labelsHidden()
                .disabled(!model.canChangeContentBlocking)
                .accessibilityIdentifier("aer-settings-content-blocking-enabled")
            }
            Text(AerL10n.string("Filters known ad and tracking services. Reload open pages to apply changes."))
                .font(.system(size: 11))
                .foregroundStyle(palette.subtle)
                .fixedSize(horizontal: false, vertical: true)
            if model.isPrivate {
                Text(AerL10n.string("Changes apply to this private window."))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.subtle)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 3)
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
                .padding(.top, 12)
            }
        }
    }

    private var permissions: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.websiteOrigins.isEmpty {
                Text(AerL10n.string("Open a website to manage its permissions."))
                    .font(.system(size: 13))
                    .foregroundStyle(palette.subtle)
                    .padding(.top, 14)
            } else {
                settingRow(AerL10n.string("Website")) {
                    Picker(AerL10n.string("Website"), selection: Binding(get: { origin }, set: { selectedOrigin = $0 })) {
                        ForEach(model.websiteOrigins, id: \.self) { value in
                            Text(value).tag(value)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 330)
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
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .disabled(!model.canChangeContentBlocking || !model.preferences.blockAds)
                    .accessibilityIdentifier("aer-settings-website-content-blocking")
                }
                rule
                permissionRow(AerL10n.string("Camera"), keyPath: \.camera, identifier: "camera")
                rule
                permissionRow(AerL10n.string("Microphone"), keyPath: \.microphone, identifier: "microphone")
                Text(AerL10n.string("macOS privacy settings still apply to the camera and microphone."))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.subtle)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 6)
                Text(AerL10n.string("Reload pages after changing permissions."))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.subtle)
                    .padding(.top, 3)
            }
        }
        .disabled(disabled)
    }

    private func permissionRow(_ title: String, keyPath: WritableKeyPath<SitePermissions, SitePermissionChoice>, identifier: String) -> some View {
        settingRow(title) {
            SitePermissionPicker(model: model, title: title, origin: origin, keyPath: keyPath)
                .frame(width: 150)
                .accessibilityIdentifier("aer-settings-website-\(identifier)")
        }
    }

    private var websiteData: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(AerL10n.string(model.isPrivate ? "Only data from this private session is shown." : "Cookies, cache and storage saved by websites on this Mac."))
                    .font(.system(size: 12))
                    .foregroundStyle(palette.subtle)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button(AerL10n.string("Refresh")) { refreshID = UUID() }
                    .controlSize(.small)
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
            } else if records.isEmpty {
                Text(AerL10n.string("No website data stored."))
                    .font(.system(size: 13))
                    .foregroundStyle(palette.subtle)
                    .padding(.vertical, 16)
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(records, id: \.self) { record in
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
                            .controlSize(.small)
                            .disabled(disabled || loading)
                            .accessibilityLabel(AerL10n.format("Clear data for %@", record.displayName))
                        }
                        .padding(.vertical, 12)
                        rule
                    }
                }
            }
        }
    }

    private func settingRow<Control: View>(_ title: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 20) {
            Text(title).font(.system(size: 13, weight: .medium))
            Spacer(minLength: 8)
            control()
        }
        .padding(.vertical, 14)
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
