import SwiftUI
import GoConnectCore

struct RuleSetLibrarySection: View {
    let store: AppStore
    @State private var editor: RuleSetEditorTarget?
    @State private var deletion: RuleSetEditorTarget?
    @State private var issue: String?
    private var value: Configuration { store.routingEditorConfiguration }
    private var editable: Bool { store.canEditActiveDirectRules && !store.subscriptionWorking && !store.companyDraftOpen }

    var body: some View {
        Section {
            HStack {
                Label("共享规则集", systemImage: "square.stack.3d.up")
                    .font(.headline)
                Text("已启用 \(value.enabledRuleSets.count) / \(value.ruleSets.count)")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if editable {
                    Menu("添加规则集", systemImage: "plus") {
                        Button("共享地址清单…") { open(.local) }
                        Button("远程规则集…") { open(.remote) }
                        Divider()
                        ForEach(DomesticRuleSet.allCases, id: \.rawValue) { kind in
                            Button(kind.name + "…") { open(.preset(kind)) }
                                .disabled(value.ruleSets.contains { $0.source == kind.source })
                        }
                    }
                    .fixedSize()
                    .disabled(value.ruleSets.count >= DirectRuleSet.maximumSets)
                }
            }
            if value.ruleSets.isEmpty {
                Text("可添加国内域名、国内 IP、共享地址或远程规则集。每条线路单独勾选，命中时直连。")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                ForEach(value.ruleSets) { set in
                    ruleRow(set, profile: value.activeProfileID)
                }
                Text("勾选只影响这条线路。编辑或手动更新会影响所有勾选它的线路。\(store.routingDraft == nil ? "下次连接生效。" : "更改先写入草稿。")")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let issue {
                Label(issue, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(AppTheme.warning)
            }
        }
        .sheet(item: $editor) { target in
            RuleSetEditor(store: store, target: target)
        }
        .confirmationDialog("从共享规则库删除「\(deletion?.previous?.name ?? "")」？",
                            isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }),
                            titleVisibility: .visible, presenting: deletion) { target in
            Button("删除规则集", role: .destructive) { perform { try store.deleteRuleSet(target) } }
            Button("取消", role: .cancel) { }
        }
    }

    private func ruleRow(_ set: DirectRuleSet, profile: UUID) -> some View {
        let users = value.linesUsing(set.id)
        let remote = set.source != nil
        return HStack(alignment: .center, spacing: 10) {
            Toggle(isOn: Binding(get: { value.activeConnection.ruleSetIDs.contains(set.id) }, set: { enabled in
                perform { try store.selectRuleSet(set, enabled: enabled, profile: profile) }
            })) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(set.name).lineLimit(1).truncationMode(.middle).help(set.name)
                    Text("\(set.count) 条 · \(users.count) 条线路使用" + (remote ? " · 手动更新" : " · 本地清单"))
                        .foregroundStyle(.secondary).font(.caption)
                }
            }
            .toggleStyle(.checkbox)
            .disabled(!editable)
            Spacer(minLength: 5)
            if editable {
                Button(remote ? "更新…" : "编辑…") {
                    open(set.preset.map(RuleSetEditorTarget.Kind.preset) ?? (remote ? .remote : .local), previous: set)
                }
                .appInlineActionStyle()
                .accessibilityLabel((remote ? "更新" : "编辑") + set.name)
            }
            Menu {
                Button("查看已保存的规则…") { open(.local, previous: set, inspect: true) }
                if editable {
                    Divider()
                    Button("删除规则集…", role: .destructive) {
                        if users.isEmpty { deletion = RuleSetEditorTarget(store: store, kind: .local, previous: set) }
                        else { issue = "请先取消勾选。仍在使用的线路有 " + users.map(\.displayName).joined(separator: "、") }
                    }
                }
            } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton).fixedSize()
            .accessibilityLabel(set.name + "的更多操作")
        }
    }

    private func open(_ kind: RuleSetEditorTarget.Kind, previous: DirectRuleSet? = nil, inspect: Bool = false) {
        issue = nil
        editor = RuleSetEditorTarget(store: store, kind: inspect ? .inspect : kind, previous: previous)
    }

    private func perform(_ action: () throws -> Void) {
        do { try action(); issue = nil }
        catch { issue = error.localizedDescription }
    }
}
