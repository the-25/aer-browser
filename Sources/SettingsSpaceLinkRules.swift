import SwiftUI

@MainActor
struct SettingsSpaceLinkRules: View {
    @ObservedObject var model: BrowserModel
    let palette: AerPalette
    @State private var linkRuleHost = ""
    @State private var linkRuleSpaceID = ""
    @State private var linkRuleError = false

    private var ruleDestination: String {
        model.previewSpaces.contains { $0.id == linkRuleSpaceID } ? linkRuleSpaceID : model.previewSpaceID
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                TextField(AerL10n.string("Site host"), text: $linkRuleHost, prompt: Text("example.net"))
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("aer-settings-space-rule-host")
                    .onChange(of: linkRuleHost) { _, _ in linkRuleError = false }
                    .onSubmit(addSpaceLinkRule)
                spacePicker(Binding(get: { ruleDestination }, set: { linkRuleSpaceID = $0 }))
                    .accessibilityIdentifier("aer-settings-space-rule-target")
                Button(AerL10n.string("Add rule"), action: addSpaceLinkRule)
                    .disabled(linkRuleHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if linkRuleError {
                Text(AerL10n.string("Could not save this rule. Check the host and the 256-rule limit."))
                    .font(.system(size: 12))
                    .foregroundStyle(palette.subtle)
            }
            ForEach(model.spaceLinkRules.keys.sorted(), id: \.self) { host in
                Rectangle().fill(palette.rule).frame(height: 1).accessibilityHidden(true)
                HStack(spacing: 8) {
                    Text(host)
                        .font(.system(size: 13))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    spacePicker(Binding(get: { model.spaceLinkRules[host] ?? ruleDestination }, set: {
                        model.setSpaceLinkRule(host, spaceID: $0)
                    }))
                    Button {
                        model.removeSpaceLinkRule(host)
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(AerL10n.format("Remove rule for %@", host))
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 14)
        .disabled(!model.canManageWebsites)
    }

    private func spacePicker(_ selection: Binding<String>) -> some View {
        Picker(AerL10n.string("Destination space"), selection: selection) {
            ForEach(model.previewSpaces) { space in Text(space.name).tag(space.id) }
        }
        .labelsHidden()
        .frame(width: 142)
    }

    private func addSpaceLinkRule() {
        guard model.setSpaceLinkRule(linkRuleHost, spaceID: ruleDestination) else {
            linkRuleError = true
            return
        }
        linkRuleHost = ""
        linkRuleError = false
    }
}
