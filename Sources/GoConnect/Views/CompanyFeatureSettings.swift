import SwiftUI
import GoConnectCore

struct CompanyFeatureSettings: View {
    @Bindable var store: AppStore
    var showMainWindow: () -> Void = {}
    @State private var configuring = false

    private var config: CompanyConnectionConfiguration {
        store.companyConfiguration
    }

    private var configuredLineName: String? {
        guard let id = config.companyProfileID else { return nil }
        return store.configuration.connections.first(where: { $0.id == id })?.displayName
    }

    private var hasSavedScope: Bool {
        config.enabled || config.companyProfileID != nil || !config.networks.isEmpty || !config.domains.isEmpty
    }

    private var dnsSummary: String {
        config.dnsServers.isEmpty ? "DNS 自动获取" : "DNS 覆盖 \(config.dnsServers.count) 个"
    }

    var body: some View {
        Section(store.hasCompanyAccessSession ? "公司网络 · 本次访问方式" : "公司网络") {
            if store.hasCompanyScope {
                CompanyAccessPicker(store: store)
            } else if config.accessMode != .off {
                Button("关闭公司网络并保留配置") {
                    do { try store.disableCompanyConnection() }
                    catch { store.companyAccessIssue = error.localizedDescription }
                }
                .appActionStyle().disabled(!store.canEditCompanyConnectionSettings)
                if let issue = store.companyAccessIssue { InlineNotice(text: issue) }
            } else if !hasSavedScope {
                Button("设置公司网络…", systemImage: "building.2") { configuring = true }
                    .appActionStyle()
                    .disabled(!store.canEditCompanyConnectionSettings)
            }

            if hasSavedScope {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(configuredLineName.map { "副线路 · " + $0 } ?? "未配置副 VPN 线路")
                                .font(.callout.weight(.medium))
                                .lineLimit(1)
                            if store.hasCompanyAccessSession {
                                Text("默认方式 · " + config.accessMode.title)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize()
                            }
                        }
                        Text("\(config.networks.count) 个网段 · \(config.domains.count) 个域名 · \(dnsSummary)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    if !store.hasCompanyAccessSession {
                        Button("配置…", systemImage: "slider.horizontal.3") { configuring = true }
                            .appActionStyle()
                            .disabled(!store.canEditCompanyConnectionSettings)
                            .fixedSize()
                    }
                }
            }

            if store.hasCompanySession {
                CompanyLinePicker(store: store)
                HStack {
                    if let line = store.companyLines.first(where: { $0.id == store.company.activeProfileID }) {
                        Text(store.company.statusTitle + " · " + line.displayName).lineLimit(1)
                    } else {
                        Text(store.company.statusTitle)
                    }
                    Spacer()
                    if !store.company.isRunning || (store.company.phase == "connected" && store.company.activeProfileID != store.selectedCompanyProfileID) {
                        Button(store.company.isRunning ? "切换并连接…" : "连接公司内网…") {
                            guard store.canConnectCompany else { return }
                            store.navigate(to: .connection)
                            showMainWindow()
                            store.connectCompany()
                        }
                        .appActionStyle()
                        .disabled(!store.canConnectCompany)
                        .fixedSize()
                    }
                }
            }

            if let reason = store.companyConnectionSettingsReadOnlyReason {
                Label(reason, systemImage: "lock")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("关闭后保留公司范围和默认线路。内网直连仅适用于可信的公司网络。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

        }
        .sheet(isPresented: $configuring) {
            CompanyConnectionSettings(store: store, initiallyEnabled: hasSavedScope ? nil : true)
        }
    }
}
