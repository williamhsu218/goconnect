import SwiftUI
import GoConnectCore

struct ConnectionModePicker: View {
    @Binding var localProxyOnly: Bool

    var body: some View {
        Picker("连接方式", selection: $localProxyOnly) {
            Text("VPN 分流").tag(false)
            Text("仅本机代理").tag(true)
        }
        .pickerStyle(.segmented)
        .accessibilityLabel("连接方式")
        .help("按线路保存。仅本机代理需在使用它的 App 中手动设置。")
    }
}

struct LocalProxyControls: View {
    let store: AppStore

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let port = store.localProxyPort {
                HStack(spacing: 8) {
                    Label("HTTP / SOCKS5", systemImage: "network")
                    Spacer(minLength: 6)
                    Text(verbatim: "127.0.0.1:\(port)")
                        .font(.system(.body, design: .monospaced).weight(.medium))
                        .textSelection(.enabled)
                }
                HStack {
                    Text("用户名")
                    Text(verbatim: "goconnect").textSelection(.enabled)
                    Spacer(minLength: 4)
                    Button("复制临时密码", systemImage: "doc.on.doc") { store.copyLocalProxyPassword() }
                        .appInlineActionStyle()
                        .disabled(store.phase != "connected")
                }
                Text("仅支持 TCP。每次重新开启后，请在 App 中更新端口和密码。")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("为需要代理的 App 提供 HTTP / SOCKS5 端口。开启后可查看地址并复制临时密码。")
                    .foregroundStyle(.secondary)
            }
            Text("系统代理、DNS 和路由保持不变。App 名单、公司副 VPN 和自动切换仅在 VPN 分流时生效。")
                .font(.caption).foregroundStyle(.secondary)
            if store.hasCompanyScope && store.companyConfiguration.accessMode != .off {
                Text(store.companyConfiguration.accessMode == .vpn
                     ? "本机代理会拒绝已配置的公司域名和 IP。访问公司网络请切回 VPN 分流。"
                     : "发给本机代理的已配置公司域名和 IP 保持直连。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
