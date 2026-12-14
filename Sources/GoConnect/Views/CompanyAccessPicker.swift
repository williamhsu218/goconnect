import SwiftUI
import GoConnectCore

struct CompanyAccessPicker: View {
    @Bindable var store: AppStore
    @State private var confirm = false
    @State private var requested: CompanyAccessMode = .off
    @State private var exceptions: [CompanyLocalApproval] = []
    @State private var approvingOnly = false

    private var mode: CompanyAccessMode { store.companyAccessMode }
    private var live: Bool { store.hasCompanyAccessSession }
    private var explanation: String {
        if let change = store.companyAccessChange {
            return change.sent ? "正在核对路由和 DNS…" : "正在等待副线路断开…"
        }
        switch mode {
        case .off: return "公司地址沿用主线路的普通分流规则。"
        case .direct: return "公司地址和域名解析走当前本地网络。请在可信的公司网络使用。"
        case .vpn: return "副线路未连接时阻断公司流量，已确认的本地例外除外。"
        }
    }
    private func summary(_ entries: [CompanyLocalApproval]) -> String {
        entries.map { "\($0.network)（\($0.interface)）" }.joined(separator: "、")
    }
    private func choose(_ value: CompanyAccessMode, approval: Bool = false) {
        guard value != mode || approval else { return }
        requested = value
        approvingOnly = approval
        exceptions = value == .vpn ? store.companyLocalCandidates : []
        if !exceptions.isEmpty && exceptions.count == store.companyConfiguration.networks.count {
            store.companyAccessIssue = "全部公司网段都在本地。请使用公司内网直连，或调整公司范围后再启用副 VPN。"
            return
        }
        if store.company.isRunning || !exceptions.isEmpty || (live && mode == .vpn && value != .vpn) {
            confirm = true
        } else {
            store.chooseCompanyAccess(value)
        }
    }
    private var confirmationText: String {
        var lines: [String] = []
        if store.company.isRunning { lines.append("将先断开当前副线路。主 VPN 保持连接。") }
        if requested != .vpn && live && mode == .vpn {
            lines.append(requested == .direct
                ? "公司地址和域名解析将改走当前本地网络。请确认这是可信的公司网络。"
                : "公司地址将恢复普通分流，原有直连规则重新生效。")
        }
        if !exceptions.isEmpty {
            lines.append("仅在本次主连接中允许以下地址走当前物理网络。请确认这是可信的公司网络。")
            lines.append(summary(exceptions))
            lines.append("其他公司网段仍由副 VPN 接管。")
        }
        return lines.joined(separator: "\n")
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker(live ? "本次访问方式" : "默认访问方式", selection: Binding(
                get: { mode }, set: { choose($0) }
            )) {
                ForEach(CompanyAccessMode.allCases, id: \.self) { access in
                    Text(access.title).tag(access)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .disabled(!store.canChooseCompanyAccess)
            .accessibilityIdentifier("CompanyAccessMode")
            Text(explanation)
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if live, let state = store.routeSnapshot?.company {
                if let items = state.localApprovals, !items.isEmpty {
                    Label("本次本地直连 · " + summary(items), systemImage: "network")
                        .font(.caption).fixedSize(horizontal: false, vertical: true)
                }
                if let count = state.suppressed, count > 0, mode == .vpn {
                    Text("本次暂停 \(count) 条重叠直连规则，原设置已保留。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else if !store.busy && mode == .vpn {
                let items = store.companyLocalCandidates
                if !items.isEmpty {
                    Text("本地网段重叠 · " + summary(items)).font(.caption).foregroundStyle(AppTheme.warning)
                    if items.count == store.companyConfiguration.networks.count {
                        Text("所有网段均在本地，请选择公司内网直连。").font(.caption)
                    } else {
                        let approved = store.companyLocalApproval == items
                        Button(approved ? "取消本次直连例外" : "确认本次直连例外…") {
                            if approved { store.approveCompanyLocal([]) }
                            else { choose(.vpn, approval: true) }
                        }
                        .appActionStyle().disabled(!store.canEditCompanyConnectionSettings)
                    }
                }
            }
            if let issue = store.companyAccessIssue { InlineNotice(text: issue) }
        }
        .alert(exceptions.isEmpty ? "切换至「\(requested.title)」？" : "允许本次本地直连？", isPresented: $confirm) {
            Button("取消", role: .cancel) {}
            Button(exceptions.isEmpty ? "切换" : "仅本次允许") {
                if approvingOnly { store.approveCompanyLocal(exceptions) }
                else { store.chooseCompanyAccess(requested, approvals: exceptions) }
            }
        } message: { Text(confirmationText) }
    }
}
