import SwiftUI
import GoConnectCore

struct ConnectionView: View {
    @Bindable var store: AppStore

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Image(nsImage: AppBranding.icon)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .frame(width: 28, height: 28)
                        .accessibilityHidden(true)
                    Text(AppBranding.displayName).font(.headline)
                }
                .frame(maxWidth: .infinity)
                if Product.isNetworkTestApp { TestWorkspaceCard(store: store) }
                VPNConnectionCard(store: store)

                if store.recoveryRequired {
                    InlineNotice(text: "网络进程尚未完全退出，已暂停重连。请导出诊断，重启 macOS 后再试。", symbol: "exclamationmark.triangle")
                }

                if !store.localProxyOnly && store.showsCompanyConnection {
                    CompanyConnectionCard(store: store)
                }

                Surface {
                    VStack(spacing: 0) {
                        ApplicationRoutingCard(store: store)
                        Divider().padding(.vertical, 8)
                        TrafficUsageCard(store: store)
                        if let source = store.homeUsageSubscription, let quota = source.quota {
                            Divider().padding(.vertical, 8)
                            HomeSharedTraffic(store: store, source: source, quota: quota)
                        }
                    }
                }
            }
            .frame(maxWidth: 632)
            .padding(.horizontal, AppTheme.pagePadding)
            .padding(.vertical, 22)
            .frame(maxWidth: .infinity)
        }
    }
}

/// The per-server estimate is separate from the Mac's own traffic history.
private struct HomeSharedTraffic: View {
    @Bindable var store: AppStore
    let source: Subscription
    let quota: SubscriptionQuota

    var body: some View {
        let time = source.payload.usageTimestamp
        let updated = Date(timeIntervalSince1970: Double(time))
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Label("VPS 共享估算", systemImage: "chart.pie").font(.callout.weight(.medium))
                    Spacer(minLength: 0)
                    Text(quota.remainingText).font(.callout.weight(.semibold)).monospacedDigit()
                }
                HStack(spacing: 8) {
                    Text(quota.warning ?? (store.usageRefresh.failedSourceID == source.id ? "自动刷新失败，保留上次用量" : quota.usedText))
                    Spacer(minLength: 0)
                    Text("更新于 \(updated.formatted(.dateTime.month().day().hour().minute().locale(Locale(identifier: "zh_CN"))))")
                }
                .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .help("\(source.payload.name) · \(quota.summary)")
            if store.subscriptionWorking {
                ProgressView().controlSize(.small).frame(width: 28)
            } else {
                Button("更新订阅", systemImage: "arrow.clockwise") { store.updateSubscription(source) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .frame(width: 28, height: 28)
                    .help("更新「\(source.payload.name)」的节点和共享流量估算")
                    .disabled(store.updateOperationBlocked || store.switchInProgress ||
                              store.checkingBackup || store.nodeLatency.isRunning ||
                              !store.configurationReadable || !store.subscriptionsReadable)
            }
        }
    }
}

struct ConnectionSummaryLink: View {
    let title: String
    let symbol: String
    let detail: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Label(title, systemImage: symbol)
                    .font(.callout.weight(.medium))
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 8)
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .multilineTextAlignment(.trailing)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(detail)
    }
}

private struct TestWorkspaceCard: View {
    let store: AppStore
    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("双 VPN 功能测试版", systemImage: "testtube.2").font(.headline)
                    Spacer()
                    Button("复制正式版线路…") { store.copyProductionProfilesForTesting() }
                        .disabled(store.busy || store.company.busy || store.company.isRunning || store.companyDraftOpen || store.profileDraft != nil)
                }
                Text("独立配置、钥匙串和测试网络服务。复制线路会包含订阅节点凭据；VPN 密码需重新输入。").font(.callout).foregroundStyle(.secondary)
                if let reason = store.networkService.testHostMessage {
                    Label(reason, systemImage: "pause.circle").font(.callout).foregroundStyle(.orange)
                } else {
                    Text("请在单独验收窗口连接；测试服务需单独授权。完成后先断开测试版，再恢复正式版连接。").font(.caption).foregroundStyle(.secondary)
                }
                Button("重新检测正式版状态") { store.networkService.refresh() }.font(.caption)
            }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
