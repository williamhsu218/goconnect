import SwiftUI
import GoConnectCore

struct RuleSetEditor: View {
    let store: AppStore
    let target: RuleSetEditorTarget
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var url = ""
    @State private var text = ""
    @State private var format: RuleSetFormat = .addresses
    @State private var enable = true
    @State private var issue: String?
    @State private var work: Task<Void, Never>?
    @State private var preview: RuleSetImport?
    @State private var saved: Data?

    private var inspecting: Bool { if case .inspect = target.kind { return true }; return false }
    private var remote: Bool { if case .local = target.kind { return false }; return true }
    private var title: String {
        if inspecting { return target.previous?.name ?? "查看规则集" }
        if preview != nil { return "确认直连规则" }
        if target.previous != nil { return remote ? "更新规则集" : "编辑共享地址" }
        return remote ? "添加远程规则集" : "添加共享地址"
    }
    private var source: String? { remote ? url.trimmingCharacters(in: .whitespacesAndNewlines) : nil }
    private var affectedLines: [String] {
        guard let previous = target.previous else { return [] }
        return target.baseline.linesUsing(previous.id).filter { $0.id != target.baseline.activeProfileID }.map(\.displayName)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.title2.weight(.semibold)).lineLimit(1).truncationMode(.middle)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if inspecting, let set = target.previous {
                        summary(set)
                        if let saved { RuleSetSearch(data: saved) }
                    } else if let preview {
                        review(preview)
                    } else {
                        fields.disabled(work != nil)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(3)
            }
            .scrollBounceBehavior(.basedOnSize)
            if let issue {
                Label(issue, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(AppTheme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            actions
        }
        .padding(20)
        .frame(width: 486, height: 398)
        .onAppear(perform: load)
        .onDisappear {
            work?.cancel()
            store.ruleSetEditorOpen = false
            store.ruleSetWorking = false
        }
    }

    @ViewBuilder private var fields: some View {
        TextField("名称", text: $name, prompt: Text("规则集名称"))
            .textFieldStyle(.roundedBorder).accessibilityLabel("规则集名称")
        switch target.kind {
        case .inspect: EmptyView()
        case .local:
            HStack {
                Text("一行一条，可粘贴域名、IP 或网段。").foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Button("填入本线路规则") {
                    text = target.baseline.directDomains.map { rule in
                        rule.isAddress ? rule.domain : (rule.includeSubdomains ? "+." : "=") + rule.domain
                    }.joined(separator: "\n")
                }
                .appInlineActionStyle()
                .disabled(target.baseline.directDomains.isEmpty || !text.isEmpty)
            }.font(.callout)
            TextEditor(text: $text)
                .font(.system(.callout, design: .monospaced))
                .frame(height: 130)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.separator))
                .accessibilityLabel("共享地址内容")
            Text("普通域名包含子域名。用 =example.com 只匹配完整域名。")
                .font(.caption).foregroundStyle(.secondary)
        case .remote:
            TextField("HTTPS 文件直链", text: $url, prompt: Text("https://example.org/direct.list"))
                .accessibilityLabel("规则集网址").textFieldStyle(.roundedBorder)
            Picker("格式", selection: $format) {
                ForEach(RuleSetFormat.allCases, id: \.rawValue) { Text($0.title).tag($0) }
            }.pickerStyle(.segmented)
            Text(format == .mihomo
                 ? "支持文本和简单的 payload 列表。普通域名只匹配完整域名，+.example.com 包含子域名。"
                 : "每行一个地址，普通域名包含子域名。也支持 DOMAIN、DOMAIN-SUFFIX、IP-CIDR 和 IP-CIDR6。")
                .font(.callout).foregroundStyle(.secondary)
            Text("仅限公开 HTTPS 直链。不要填写订阅、令牌或账号信息。只在点击下载时访问，失败时保留原规则。")
                .font(.caption).foregroundStyle(.secondary)
        case .preset(let preset):
            Text(preset == .geosite ? "按域名直连，包含 .cn 等整段后缀。命中后使用原网络解析。"
                 : "按已知目标 IP 直连，包含 IPv4 和 IPv6 网段。不会为了匹配 IP 额外解析域名。")
            LabeledContent("来源", value: "MetaCubeX / meta-rules-dat")
            Text(verbatim: preset.source).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            Text("首次使用需下载。只使用你确认过的本机副本，不会自动更新。第三方分类可能会改变部分网站的访问出口。")
                .font(.callout).foregroundStyle(.secondary)
        }
        if let previous = target.previous {
            Text("上次保存 \(previous.count) 条 · " + date(previous)).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func date(_ set: DirectRuleSet) -> String {
        Date(timeIntervalSince1970: TimeInterval(set.updated)).formatted(date: .abbreviated, time: .shortened)
    }

    @ViewBuilder private func summary(_ set: DirectRuleSet) -> some View {
        Text("域名 \(set.domains) 条 · IP / 网段 \(set.addresses) 条")
            .font(.headline).monospacedDigit()
        if let source = set.source {
            Text(verbatim: source).lineLimit(2).help(source).textSelection(.enabled)
        }
        Text(date(set) + " · SHA-256 " + set.digest.prefix(12) + "…")
            .font(.caption).foregroundStyle(.secondary).help(set.digest)
    }

    @ViewBuilder private func review(_ preview: RuleSetImport) -> some View {
        Text(preview.record.name).font(.headline).lineLimit(1)
        Toggle("在「\(target.baseline.activeConnection.displayName)」启用", isOn: $enable)
            .toggleStyle(.checkbox).lineLimit(2)
            .onChange(of: enable) { _, _ in issue = nil }
        if !affectedLines.isEmpty {
            Label("同时更新 " + affectedLines.joined(separator: "、"), systemImage: "arrow.triangle.branch")
                .font(.callout).foregroundStyle(AppTheme.warning)
        }
        summary(preview.record)
        if let removed = preview.removed {
            Text("新增 \(preview.added) 条 · 移除 \(removed) 条").monospacedDigit()
        } else if preview.previous != nil {
            Text("旧缓存不可用，保存后会替换整组规则。").foregroundStyle(AppTheme.warning)
        }
        if !preview.topLevelSuffixes.isEmpty {
            let names = preview.topLevelSuffixes.prefix(6).map { "." + $0 }.joined(separator: "、")
            Label("整段直连后缀共 \(preview.topLevelSuffixes.count) 个，包括 " + names, systemImage: "info.circle")
                .font(.caption).foregroundStyle(AppTheme.warning)
        }
        Text(target.draft != nil ? "仅更新草稿，当前连接保持不变。" :
             (enable ? "命中的请求将通过原网络，下次连接生效。" : "保存到规则库，当前线路不启用这组规则。"))
            .font(.callout).foregroundStyle(.secondary)
        RuleSetSearch(data: preview.data, changes: preview.removed == nil ? nil : preview)
    }

    private var actions: some View {
        HStack(spacing: 10) {
            if work != nil {
                ProgressView().controlSize(.small)
                Text(remote ? "下载并检查规则…" : "检查规则…").font(.callout)
            } else if preview != nil {
                Button("返回修改") { issue = nil; preview = nil }
            }
            Spacer()
            Button(inspecting ? "完成" : "取消") { work?.cancel(); dismiss() }
                .keyboardShortcut(.cancelAction)
            if let preview {
                Button(target.draft != nil ? "加入草稿" : (enable ? "保存并启用" : "保存到规则库")) {
                    do {
                        try store.confirmRuleSet(preview, target: target, enable: enable)
                        dismiss()
                    } catch RuleSetError.limit where target.previous != nil || target.baseline.ruleSets.count < DirectRuleSet.maximumSets {
                        issue = "保存后有线路会超过 24 万条或 8 MiB。请先减少该线路勾选的规则集。"
                    } catch { issue = error.localizedDescription }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!store.canWriteRouting)
            } else if !inspecting {
                Button(remote ? "下载并预览" : "预览规则", action: prepare)
                    .buttonStyle(.borderedProminent)
                    .disabled(work != nil || name.isEmpty || (remote ? url.isEmpty : text.isEmpty))
            }
        }
    }

    private func load() {
        store.ruleSetEditorOpen = true
        if case .preset(let preset) = target.kind {
            name = preset.name
            format = .mihomo
            url = preset.source
        }
        guard let previous = target.previous else { return }
        name = previous.name
        format = previous.format
        url = previous.source ?? ""
        enable = target.baseline.activeConnection.ruleSetIDs.contains(previous.id)
        guard inspecting || !remote else { return }
        do {
            let data = try store.file.ruleSetCache.read(previous)
            if inspecting { saved = data }
            else { text = String(decoding: data, as: UTF8.self) }
        } catch { issue = error.localizedDescription }
    }

    private func prepare() {
        guard work == nil else { return }
        issue = nil
        store.ruleSetWorking = true
        work = Task { @MainActor in
            do {
                let result = try await RuleSetSource.prepare(name: name, source: source, format: format, text: text,
                                                              previous: target.previous, cache: store.file.ruleSetCache,
                                                              runtime: store.transportRuntime)
                try Task.checkCancellation()
                preview = result
            } catch {
                if !Task.isCancelled { issue = error.localizedDescription }
            }
            if !Task.isCancelled { store.ruleSetWorking = false; work = nil }
        }
    }
}

private struct RuleSetSearch: View {
    private enum Scope: String, CaseIterable { case all = "全部", additions = "新增", removals = "移除" }
    private struct Search: Equatable {
        let query: String
        let scope: Scope
    }

    let data: Data
    var changes: RuleSetImport?
    @State private var query = ""
    @State private var scope = Scope.all
    @State private var completed: Search?
    @State private var results: [String] = []

    var body: some View {
        let search = Search(query: query, scope: scope)
        VStack(alignment: .leading, spacing: 6) {
            if changes != nil {
                Picker("查看规则", selection: $scope) {
                    ForEach(Scope.allCases, id: \.rawValue) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented)
            }
            TextField("搜索规则文本", text: $query)
                .textFieldStyle(.roundedBorder).accessibilityLabel("搜索规则文本")
            Text("最多显示 12 条。+. 包含子域名，= 只匹配完整域名。")
                .font(.caption).foregroundStyle(.secondary)
            if completed != search {
                Text("正在搜索…").foregroundStyle(.secondary)
            } else if results.isEmpty {
                Text("没有匹配的规则").foregroundStyle(.secondary)
            } else {
                ForEach(results, id: \.self) { line in
                    Text(verbatim: line).textSelection(.enabled)
                        .font(.system(.callout, design: .monospaced))
                }
            }
        }
        .task(id: search) {
            if !search.query.isEmpty { try? await Task.sleep(for: .milliseconds(150)) }
            guard !Task.isCancelled else { return }
            let content = switch search.scope {
            case .all: data
            case .additions: changes?.additions ?? Data()
            case .removals: changes?.removals ?? Data()
            }
            let matches = await Task.detached(priority: .userInitiated) {
                RuleSetSnapshot.matches(in: content, query: search.query)
            }.value
            guard !Task.isCancelled else { return }
            results = matches
            completed = search
        }
    }
}
