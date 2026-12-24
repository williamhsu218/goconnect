import Foundation
import GoConnectCore

/// The saved selection stays unchanged while the new route is tested. The
/// previous node is the actual live snapshot, which may itself be a backup.
struct LineSwitch {
    let id = UUID()
    let original: Configuration
    let proposed: Configuration
    let company: CompanyConnectionConfiguration
    let previous: SubscriptionNode?
    let target: SubscriptionNode?
    let automatic: Bool
    var restoring = false

    var detail: String {
        if restoring { return "新线路未通过检查，正在恢复原连接。可随时停止。" }
        return automatic ? "主节点连续异常，正在切换到已检测的备用节点。可随时停止。"
                         : "正在重连并检查新配置，检查通过后保存。可随时停止。"
    }
}

extension AppStore {
    var runtimeConfiguration: Configuration {
        guard let change = lineSwitch, !change.restoring else { return configuration }
        return change.proposed
    }

    var restartBlockReason: String? {
        if !safeToRestartLine {
            return "请先结束公司副连接并恢复公司网络的默认访问方式，或手动断开后保存草稿。"
        }
        if companyConfiguration.accessMode == .vpn && !companyLocalCandidates.isEmpty {
            return "公司网段与原网络重叠，请手动断开后保存，再确认本地例外。"
        }
        return nil
    }

    func beginLineSwitch(to next: Configuration, node: SubscriptionNode?, automatic: Bool,
                         reconnectPassword: String = "", targetPassword: String = "") throws {
        guard !Product.isIsolatedTestApp else {
            throw CompanyConnectionError.invalid("此隔离测试包不接管系统网络。草稿已保留。")
        }
        guard !next.activeConnection.localProxyOnly else {
            throw CompanyConnectionError.invalid("目标线路使用仅本机代理。请先手动断开，再切换线路。")
        }
        guard canBeginRoutingDraft, localReady, routeSnapshot?.state == "ready",
              try file.load() == configuration, try companyFile.load() == companyConfiguration,
              (configuration.activeConnection.subscription == nil) == (sessionSubscriptionNode == nil),
              (next.activeConnection.subscription == nil) == (node == nil) else { throw ConfigurationError.profileChanged }
        if let reason = restartBlockReason { throw CompanyConnectionError.invalid(reason) }
        if automatic {
            guard catalogMatchesDisk, next == configuration, routingDraft == nil, let node, node == designatedBackup,
                  !usingBackup, sessionSubscriptionNode == selectedSubscriptionNode,
                  !failoverMonitor.attempted,
                  NodeFailoverMonitor.isConfirmedFailure(pathHealth, now: Self.nowMilliseconds) else {
                throw ConfigurationError.profileChanged
            }
        } else {
            guard routingDraft?.proposed == next, routingDraft?.original == configuration,
                  routingDraft?.hasChanges == true else { throw ConfigurationError.profileChanged }
        }

        func secret(for line: SavedConnection, entered: String) throws -> String? {
            guard line.subscription == nil else { return nil }
            let profile = line.profile
            let value = try entered.isEmpty && profile.rememberPassword
                ? keychain.read(profile.id) ?? "" : entered
            guard !value.isEmpty, !value.contains("\n"), !value.contains("\r") else {
                throw CompanyConnectionError.invalid("请提供「\(line.displayName)」的本次连接密码，或手动断开后保存草稿。")
            }
            return value
        }
        // A password for the previous gateway must never reach another one.
        let previous = try secret(for: configuration.activeConnection, entered: reconnectPassword)
        let target = try configuration.activeProfileID == next.activeProfileID
            ? previous : secret(for: next.activeConnection, entered: targetPassword)
        var reservation: CompanyReservation?
        if companyConfiguration.accessMode != .off {
            reservation = try CompanyGatewayResolver.reservation(companyConfiguration, configuration: next, primaryNode: node)
        } else if hasCompanyScope(in: next) {
            reservation = try? CompanyGatewayResolver.reservation(companyConfiguration, configuration: next, primaryNode: node)
        }
        try preflightSwitch(next, company: reservation)
        let change = LineSwitch(original: configuration, proposed: next, company: companyConfiguration,
                                previous: sessionSubscriptionNode, target: node, automatic: automatic)
        if automatic { failoverMonitor.markAttempt() }
        startLineSwitch(change, previousPassword: previous, targetPassword: target)
    }

    func switchInputsUnchanged(_ change: LineSwitch) -> Bool {
        guard lineSwitch?.id == change.id, configuration == change.original, companyConfiguration == change.company,
              (try? file.load()) == change.original, (try? companyFile.load()) == change.company,
              !updateOperationBlocked, !recoveryRequired else { return false }
        if change.previous != nil || change.target != nil {
            guard catalogMatchesDisk else { return false }
        }
        if change.automatic { return designatedBackup == change.target }
        return routingDraft?.proposed == change.proposed && routingDraft?.original == change.original
    }

    func commitLineSwitch(_ change: LineSwitch) throws {
        guard switchInputsUnchanged(change), phase == "connected", routeSnapshot?.state == "ready",
              sessionSubscriptionNode == change.target else { throw ConfigurationError.profileChanged }
        if change.automatic { return }
        try file.save(change.proposed)
        configuration = change.proposed
        file.ruleSetCache.discard(change.original.ruleSets, keeping: configuration.ruleSets)
        if routingDraft?.changesNode == true {
            password = ""
            resetApplicationListFilters()
            failoverMonitor = NodeFailoverMonitor()
        }
        routingDraft = nil
        reviewingRoutingDraft = false
        pruneRetainedSubscriptionNodes(for: configuration)
    }
}
