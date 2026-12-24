import SwiftUI
import UniformTypeIdentifiers
import GoConnectCore

struct DirectRuleTextDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.plainText] }
    var text: String
    init(rules: [DomainRule]) { text = DirectRuleFile.export(rules) }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents,
              let value = String(data: data, encoding: .utf8) else { throw DirectRuleFileError.encoding }
        text = value
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

struct DirectRuleImportView: View {
    let preview: DirectRuleImport
    let targetName: String
    let savesImmediately: Bool
    let confirm: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(preview.source == nil ? "导入直连地址" : "复制直连规则").font(.title2.weight(.semibold))
            VStack(alignment: .leading, spacing: 4) {
                if let source = preview.source {
                    Text("来源线路 · \(source.name)").help(source.name)
                }
                Text("目标线路 · \(targetName)").help(targetName)
            }.lineLimit(2).truncationMode(.middle).fixedSize(horizontal: false, vertical: true)
            Text("新增 \(preview.additions.count) 条 · 已有 \(preview.existingCount) 条")
                .font(.headline)
            Text(savesImmediately
                 ? "确认后立即保存到当前线路，下次连接生效。已有规则保留。"
                 : "确认后只合并到草稿。保存草稿前，当前线路保持不变。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if preview.conflictCount > 0 {
                Label("\(preview.conflictCount) 条同名域名的匹配范围不同，将保留已有设置。", systemImage: "info.circle")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if preview.additions.isEmpty {
                ContentUnavailableView("没有新增地址", systemImage: "checkmark.circle",
                                       description: Text("这些地址已在目标线路中。"))
                    .frame(height: 124)
            } else {
                List(preview.additions) { rule in
                    HStack {
                        Text(rule.domain).textSelection(.enabled).help(rule.domain)
                        Spacer()
                        Text(rule.isAddress ? "IP / 网段" : rule.includeSubdomains ? "含子域名" : "仅此域名")
                            .font(.caption).foregroundStyle(.secondary).fixedSize()
                    }
                }.frame(height: min(210, max(90, CGFloat(preview.additions.count) * 28 + 12)))
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(savesImmediately ? "合并并保存" : "合并到草稿") { confirm(); dismiss() }
                    .keyboardShortcut(.defaultAction).disabled(preview.additions.isEmpty)
            }
        }.padding(24).frame(width: 520)
    }
}
