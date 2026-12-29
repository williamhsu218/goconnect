import SwiftUI

/// Snapshot supplied by the selected subscription. Refresh via the existing update button.
struct SubscriptionUsageCard: View {
    let quota: SubscriptionQuota

    private var balance: some View {
        Text(quota.remainingText).font(.headline).monospacedDigit()
    }

    private var usage: some View {
        Text(quota.usedText).font(.callout).monospacedDigit().foregroundStyle(.secondary)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Image(systemName: "chart.pie").foregroundStyle(AppTheme.accent)
                Text(quota.estimated ? "整机共享估算" : "套餐流量").font(.callout.weight(.medium))
                if let warning = quota.warning {
                    Label(warning, systemImage: "exclamationmark.circle").font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    balance.fixedSize()
                    Spacer(minLength: 0)
                    usage.fixedSize()
                }
                VStack(alignment: .leading, spacing: 3) { balance; usage }
            }
            ProgressView(value: quota.fraction)
                .controlSize(.small)
                .tint(quota.fraction >= 0.9 ? AppTheme.warning : AppTheme.accent)
                .accessibilityLabel("已用比例")
            if let detail = quota.detail {
                Text(detail).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .cardSurface()
        .accessibilityElement(children: .combine)
        .help(quota.estimated ? "按整台服务器的网卡收发合计估算。点击“更新订阅”可刷新，实际用量以服务商为准。" : "点击“更新订阅”获取服务商提供的用量。")
    }
}
