import SwiftUI
import GoConnectCore

struct DirectAppDNSOption: View {
    @Binding var enabled: Bool

    var body: some View {
        Toggle(isOn: $enabled) {
            VStack(alignment: .leading, spacing: 2) {
                Text("直连 App 使用原网络 DNS")
                Text("仅在直连名单非空时生效。原网络可见这些域名，依赖真实 DNS 地址的应用可能不兼容。")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .toggleStyle(.switch)
        .accessibilityLabel("直连 App 使用原网络 DNS")
        .help("通过临时地址识别发起连接的 App。连接时自动避让已用网段，公司域名和明确的直连规则仍优先。")
    }
}

struct RoutingChangesBar: View {
    let store: AppStore

    var body: some View {
        HStack(spacing: 12) {
            if let change = store.lineSwitch {
                ProgressView().controlSize(.small)
                Text(change.detail).font(.callout)
                Spacer()
                Button("停止重连") { store.disconnect(source: .mainWindow) }.appActionStyle()
            } else if let draft = store.routingDraft {
                Label("分流草稿", systemImage: "square.and.pencil")
                    .font(.callout.weight(.medium))
                Picker("分流模式", selection: Binding(get: { store.routingEditorConfiguration.routingMode },
                                                    set: store.updateRoutingMode)) {
                    ForEach(RoutingMode.allCases) { mode in Text(mode.title).tag(mode) }
                }
                .labelsHidden().fixedSize().disabled(!store.canWriteRouting)
                Spacer(minLength: 0)
                Button("放弃") { store.discardRoutingDraft() }.appActionStyle()
                Button("检查并应用…") { store.reviewingRoutingDraft = true }
                    .appActionStyle()
                    .disabled(!draft.hasChanges || !store.canWriteRouting)
            } else {
                Label("当前规则持续生效，确认后才会重连。", systemImage: "lock")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button("在线编辑", systemImage: "square.and.pencil") { store.beginRoutingDraft() }
                    .appActionStyle()
            }
        }
        .padding(.horizontal, AppTheme.pagePadding)
        .padding(.vertical, 7)
        .background(AppTheme.selectedBackground)
    }
}

struct RoutingReview: View {
    let store: AppStore
    let draft: RoutingDraft
    @State private var secret = ""
    @State private var targetSecret = ""
    @Environment(\.dismiss) private var dismiss

    private var usesPassword: Bool { store.busy && draft.original.activeConnection.subscription == nil }
    private var targetUsesPassword: Bool {
        store.busy && draft.proposed.activeConnection.subscription == nil &&
            draft.proposed.activeProfileID != draft.original.activeProfileID
    }
    private var blocked: String? { store.busy ? store.restartBlockReason : nil }

    var body: some View {
        let old = draft.original.activeConnection, next = draft.proposed.activeConnection
        VStack(alignment: .leading, spacing: 16) {
            Text(store.busy ? "确认重连" : "保存分流草稿").font(.title2.weight(.semibold))
            VStack(alignment: .leading, spacing: 9) {
                LabeledContent("线路", value: old.id == next.id ? next.displayName : "\(old.displayName) → \(next.displayName)")
                if let node = next.subscription?.nodeName {
                    let previous = store.sessionSubscriptionNode?.name ?? old.subscription?.nodeName
                    let target = draft.changesNode || !store.busy ? node : previous ?? node
                    LabeledContent("节点", value: previous.map { $0 == target ? target : "\($0) → \(target)" } ?? target)
                }
                LabeledContent("分流模式", value: old.routingMode == next.routingMode ? next.routingMode.title : "\(old.routingMode.title) → \(next.routingMode.title)")
                if draft.changesRules {
                    changes("代理名单", old.applications, next.applications)
                    changes("直连名单", old.excludedApplications, next.excludedApplications)
                    changes("直连域名与 IP", old.directDomains, next.directDomains)
                    changes("本线路启用的规则集", old.ruleSetIDs, next.ruleSetIDs)
                    if draft.original.ruleSets != draft.proposed.ruleSets {
                        LabeledContent("共享规则库", value: "已修改 · 共 \(draft.proposed.ruleSets.count) 组")
                    }
                    if next.routingMode == .global {
                        LabeledContent("直连 App 的 DNS", value: next.usesDirectAppDNS ? "原网络" : "默认代理解析")
                    }
                }
                if old.failover != nil && next.failover == nil {
                    Text("更换主节点后需重新选择备用节点。").font(.callout).foregroundStyle(.secondary)
                }
            }
            .lineLimit(2).truncationMode(.middle)
            if let blocked {
                Label(blocked, systemImage: "lock").foregroundStyle(.secondary)
            } else if store.busy {
                if usesPassword {
                    SecureField("原线路密码" + (old.profile.rememberPassword ? "，留空使用钥匙串" : "，仅本次使用"), text: $secret)
                }
                if targetUsesPassword {
                    SecureField("新线路密码" + (next.profile.rememberPassword ? "，留空使用钥匙串" : "，仅本次使用"), text: $targetSecret)
                }
                Label("重连期间 VPN 会短暂断开，流量可能走原网络。新线路检查通过后才保存，失败时会尝试恢复原线路。", systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("当前已断开。更改将在下次连接时生效。").foregroundStyle(.secondary)
            }
            HStack(spacing: 12) {
                Button("放弃更改") { store.discardRoutingDraft() }
                Spacer()
                Button("继续编辑") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(store.busy ? "确认重连" : "保存更改") {
                    store.applyRoutingDraft(draft, reconnectPassword: secret, targetPassword: targetSecret)
                    secret = ""
                    targetSecret = ""
                }
                .buttonStyle(.borderedProminent)
                .disabled(blocked != nil || !store.canWriteRouting || !draft.hasChanges ||
                          (usesPassword && !old.profile.rememberPassword && secret.isEmpty) ||
                          (targetUsesPassword && !next.profile.rememberPassword && targetSecret.isEmpty))
            }
        }
        .padding(24).frame(width: 480)
    }

    @ViewBuilder private func changes<T: Equatable>(_ title: String, _ before: [T], _ after: [T]) -> some View {
        if before != after {
            let added = after.filter { !before.contains($0) }.count
            let removed = before.filter { !after.contains($0) }.count
            LabeledContent(title, value: "新增 \(added) · 移除 \(removed) · 共 \(after.count)")
        }
    }
}

struct BackupSettings: View {
    let store: AppStore
    private let profile: UUID
    private let source: UUID?
    private let primary: SubscriptionNode?
    private let options: [SubscriptionNode]
    @State private var selected: String?
    @State private var issue: String?
    @Environment(\.dismiss) private var dismiss

    init(store: AppStore) {
        self.store = store
        profile = store.configuration.activeProfileID
        source = store.selectedSubscription?.id
        primary = store.selectedSubscriptionNode
        options = store.backupOptions
        _selected = State(initialValue: store.designatedBackup?.name)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("备用节点").font(.title2.weight(.semibold))
            LabeledContent("主节点", value: primary?.name ?? "节点不可用").lineLimit(2)
            Picker("故障时自动切换到", selection: $selected) {
                Text("关闭自动切换").tag(String?.none)
                ForEach(options) { node in Text(node.name).tag(Optional(node.name)) }
            }
            if options.isEmpty {
                Text("当前订阅没有其他兼容节点。").font(.callout).foregroundStyle(.secondary)
            } else if store.designatedBackup == nil && store.configuration.activeConnection.failover != nil {
                Text("已选节点发生变化，自动切换已暂停。请重新选择。").foregroundStyle(.secondary)
            }
            Text("原网络可用且主节点 HTTPS 和 DNS 连续异常时，先独立测试备用节点。通过后才切换。每次手动连接最多切换一次，不改主节点。")
                .fixedSize(horizontal: false, vertical: true)
            Label("切换时 VPN 会短暂断开，流量可能走原网络。公司副连接运行或编辑配置时暂停切换。", systemImage: "info.circle")
                .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
            if let issue { Text(issue).foregroundStyle(AppTheme.warning) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存设置") {
                    do {
                        let backup = options.first { $0.name == selected }
                        guard source == store.selectedSubscription?.id, primary == store.selectedSubscriptionNode,
                              selected == nil || backup != nil else { throw ConfigurationError.profileChanged }
                        try store.setBackup(backup, for: profile)
                        dismiss()
                    } catch { issue = error.localizedDescription }
                }
                .buttonStyle(.borderedProminent).disabled(!store.canConfigureBackup)
            }
        }
        .padding(24).frame(width: 460)
    }
}
