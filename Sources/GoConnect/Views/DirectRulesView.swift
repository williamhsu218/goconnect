import SwiftUI
import GoConnectCore

struct DirectRulesView: View {
    let store: AppStore

    var body: some View {
        let connection = store.routingEditorConfiguration.activeConnection
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                PageHeading(title: "直连域名与 IP", subtitle: "\(store.routingDraft == nil ? "当前线路" : "草稿线路") · \(connection.displayName)")
                if let reason = store.directRulesReadOnlyReason {
                    Label(reason, systemImage: "lock")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, AppTheme.pagePadding)
            .padding(.top, AppTheme.pagePadding)

            Form {
                RuleSetLibrarySection(store: store)
                DomainRulesEditor(
                    targetName: connection.displayName,
                    readSources: { DirectRuleSource.available(in: store.routingEditorConfiguration, excluding: connection.id) },
                    readRules: { store.routingEditorConfiguration.directDomains },
                    writeRules: { try store.saveDirectRules($0, for: connection.id) },
                    readOnly: !store.canEditActiveDirectRules,
                    savesImmediately: store.routingDraft == nil
                )
                .id(store.routingDraft?.id ?? connection.id)
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
        }
        .frame(maxWidth: AppTheme.contentWidth)
        .frame(maxWidth: .infinity)
    }
}
