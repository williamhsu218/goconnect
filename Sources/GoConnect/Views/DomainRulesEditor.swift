import SwiftUI
import GoConnectCore
import UniformTypeIdentifiers

/// The enclosing page owns the rule list and decides when changes are saved.
struct DomainRulesEditor: View {
    let targetName: String
    let readSources: () -> [DirectRuleSource]
    let readRules: () -> [DomainRule]
    let writeRules: ([DomainRule]) throws -> Void
    var readOnly = false
    var savesImmediately = false
    @State private var domain = ""
    @State private var subdomains = true
    @State private var error: String?
    @State private var importing = false
    @State private var exporting = false
    @State private var showingHelp = false
    @State private var importPreview: DirectRuleImport?
    private var rules: [DomainRule] { readRules() }

    var body: some View {
        Section("\(savesImmediately ? "规则" : "直连域名与 IP") · \(rules.count) / \(DomainRule.maximumCount) 条") {
            Text("本线路的手动规则优先于 App 名单。本机代理也会使用这些规则。")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { fileActions; copyMenu }
                    .fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 8) { fileActions; copyMenu }
            }
            if !readOnly {
                HStack(spacing: 12) {
                    TextField("域名或 IP", text: $domain, prompt: Text("example.com 或 192.168.2.0/24"))
                        .labelsHidden().textFieldStyle(.roundedBorder)
                        .frame(maxWidth: .infinity)
                        .accessibilityLabel("添加直连域名或 IP").onSubmit(add)
                    Button("添加规则", systemImage: "plus", action: add)
                        .appActionStyle()
                        .fixedSize(horizontal: true, vertical: false)
                        .disabled(domain.isEmpty)
                }
                Toggle("包含子域名", isOn: $subdomains).font(.callout)
                    .disabled((try? DomainRule(domain).isAddress) == true)
                Text(savesImmediately ? "更改自动保存，下次连接生效。" : "更改只写入草稿，保存后生效。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let error {
                Label {
                    Text(error).foregroundStyle(.primary)
                } icon: {
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
                }
                .font(.caption)
            }
            if rules.isEmpty {
                Text("尚未添加手动规则。本地网络、Tailscale 和已勾选的共享规则仍生效。").font(.callout).foregroundStyle(.secondary).padding(.vertical, 20)
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(rules) { rule in
                        if rule.id != rules.first?.id { Divider() }
                        HStack(spacing: 12) {
                            Image(systemName: rule.isAddress ? "network" : "globe").foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(rule.domain).font(.body.weight(.medium)).textSelection(.enabled)
                                Text(rule.isAddress ? (rule.domain.contains("/") ? "IP 网段" : "IP 地址") : (rule.includeSubdomains ? "域名及子域名" : "仅完整域名")).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if !readOnly {
                                Button { apply(rules.filter { $0.id != rule.id }) } label: { Image(systemName: "trash") }
                                    .buttonStyle(.borderless).accessibilityLabel("移除 \(rule.domain)")
                            }
                        }.padding(.vertical, 10)
                    }
                }
            }
            FullRowDisclosure("匹配与导入说明", isExpanded: $showingHelp) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("手动规则按线路独立保存。根据目标 IP 和可识别的域名匹配。加密隐藏域名或仅使用 IP 的请求可能无法匹配域名规则。仅添加确实需要直连的子网，避免把公司内网一并放行。")
                    Text("支持 UTF-8 文本，每行一个域名、IP 或网段。也可以从其他线路复制已保存的规则。确认后只合并新增项，后续修改互不影响。")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 6)
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.plainText, UTType(filenameExtension: "list") ?? .plainText]) { result in
            guard !readOnly else { return }
            do {
                let url = try result.get()
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                importPreview = try DirectRuleImport(imported: DirectRuleFile.read(url), existing: rules)
                error = nil
            } catch let issue as CocoaError where issue.code == .userCancelled {
                // Closing the file picker leaves the draft untouched.
            } catch { self.error = error.localizedDescription }
        }
        .fileExporter(isPresented: $exporting, document: DirectRuleTextDocument(rules: rules),
                      contentType: .plainText, defaultFilename: "GoConnect-直连地址") { result in
            if case .failure(let issue) = result, (issue as? CocoaError)?.code != .userCancelled {
                error = issue.localizedDescription
            }
        }
        .sheet(item: $importPreview) { preview in
            DirectRuleImportView(preview: preview, targetName: targetName, savesImmediately: savesImmediately) {
                guard !readOnly else { return }
                do {
                    apply(try preview.confirmedRules(current: rules, sources: readSources()))
                } catch {
                    self.error = "来源或目标线路已变化，请重新预览。"
                }
            }
        }
        .onChange(of: readOnly) { _, locked in
            if locked { importing = false; importPreview = nil }
        }
    }

    private var fileActions: some View {
        HStack(spacing: 12) {
            Button("导入地址…", systemImage: "square.and.arrow.down") { importing = true }
                .appInlineActionStyle().disabled(readOnly)
            Button("导出地址…", systemImage: "square.and.arrow.up") { exporting = true }
                .appInlineActionStyle().disabled(rules.isEmpty)
        }
    }

    @ViewBuilder private var copyMenu: some View {
        let sources = readSources()
        if !sources.isEmpty {
            Menu("从线路复制", systemImage: "doc.on.doc") {
                ForEach(sources) { source in
                    Button("\(source.name) · \(source.rules.count) 条") {
                        guard !readOnly else { return }
                        do {
                            importPreview = try DirectRuleImport(copying: source, existing: rules)
                            error = nil
                        } catch { self.error = error.localizedDescription }
                    }
                }
            }
            .menuStyle(.borderlessButton).fixedSize().disabled(readOnly)
            .help("预览其他线路已保存的直连规则，仅复制新增项")
        }
    }

    private func add() {
        guard !readOnly else { return }
        do {
            let rule = try DomainRule(domain, includeSubdomains: subdomains)
            guard rules.count < DomainRule.maximumCount || rules.contains(where: { $0.id == rule.id }) else { throw ConfigurationError.invalidDomainRules }
            if apply(rules.filter { $0.id != rule.id } + [rule]) { domain = "" }
        } catch { self.error = error.localizedDescription }
    }

    @discardableResult
    private func apply(_ replacement: [DomainRule]) -> Bool {
        do {
            try writeRules(replacement)
            error = nil
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }
}
