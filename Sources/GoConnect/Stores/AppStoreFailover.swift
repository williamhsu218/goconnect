import Foundation
import GoConnectCore

extension AppStore {
    var usingBackup: Bool {
        guard let selection = configuration.activeConnection.subscription, let node = sessionSubscriptionNode else { return false }
        return node.name != selection.nodeName
    }

    var backupOptions: [SubscriptionNode] {
        guard let source = selectedSubscription, let selected = selectedSubscriptionNode else { return [] }
        return source.payload.nodes.filter { node in
            node.name != selected.name && (!hasCompanyScope || companyConfiguration.accessMode == .off ||
                ["hysteria2", "vless"].contains(node.type))
        }
    }

    var designatedBackup: SubscriptionNode? {
        guard let choice = configuration.activeConnection.failover,
              let selection = configuration.activeConnection.subscription,
              choice.subscriptionID == selection.subscriptionID,
              let source = selectedSubscription,
              let primary = source.payload.nodes.first(where: { $0.name == selection.nodeName }),
              choice.primaryKey == NodeLatencyStore.key(primary, subscriptionID: source.id),
              let backup = backupOptions.first(where: { $0.name == choice.backupName }),
              choice.backupKey == NodeLatencyStore.key(backup, subscriptionID: source.id)
        else { return nil }
        return backup
    }

    var canConfigureBackup: Bool {
        !localProxyOnly && configurationReadable && subscriptionsReadable && !subscriptionWorking && !updateOperationBlocked &&
        !nodeLatency.isRunning && !checkingBackup && !nodeRecovery.pending && !networkRecoveryActive && !recoveryRequired &&
        !companyDraftOpen && profileDraft == nil && routingDraft == nil && !networkService.working &&
        (!busy || (phase == "connected" && !testOnly)) &&
        configuration.activeConnection.subscription != nil
    }

    func setBackup(_ backup: SubscriptionNode?, for id: UUID) throws {
        guard canConfigureBackup, configuration.activeProfileID == id, try file.load() == configuration,
              let index = configuration.connections.firstIndex(where: { $0.id == id }) else {
            throw ConfigurationError.profileChanged
        }
        var value = configuration
        if let backup {
            guard catalogMatchesDisk, let source = selectedSubscription, let primary = selectedSubscriptionNode,
                  source.payload.nodes.contains(primary), backupOptions.contains(backup),
                  sessionSubscriptionNode == nil || sessionSubscriptionNode == primary || usingBackup else {
                throw CompanyConnectionError.invalid("订阅已变化，请重新连接或重新选择节点。")
            }
            value.connections[index].failover = NodeFailoverPreference(
                subscriptionID: source.id, primaryKey: NodeLatencyStore.key(primary, subscriptionID: source.id),
                backupName: backup.name, backupKey: NodeLatencyStore.key(backup, subscriptionID: source.id))
        } else {
            value.connections[index].failover = nil
        }
        try file.save(value)
        configuration = value
        show(backup == nil ? "已关闭自动切换。当前连接保持不变。" : "已设置备用节点。仅在主节点连续异常且备用节点通过检测时切换。")
    }

    var safeToRestartLine: Bool {
        !company.isRunning && !company.busy && !company.hasLiveTransport &&
        company.phase != "quarantined" && companyAccessChange == nil &&
        companyAccessMode == companyConfiguration.accessMode && companyConfigurationReadable &&
        (companyReservation?.accessMode ?? companyConfiguration.accessMode) == companyConfiguration.accessMode &&
        routeSnapshot?.company?.localApprovals?.isEmpty != false &&
        companyLocalApproval.isEmpty && companyReservation?.localApprovals?.isEmpty != false
    }

    var canMaintainNode: Bool {
        !localProxyOnly && phase == "connected" && routeSnapshot?.state == "ready" && !testOnly &&
        !switchInProgress && !nodeRecovery.pending &&
        !Product.isIsolatedTestApp && !ruleSetEditorOpen && !ruleSetWorking && !showingBackupSettings && !updateOperationBlocked &&
        !networkRecoveryActive && !recoveryRequired && !networkService.working && !passwordRequested &&
        !nodeLatency.isRunning && !subscriptionWorking && !companyDraftOpen && profileDraft == nil &&
        routingDraft == nil && safeToRestartLine && configurationReadable && subscriptionsReadable &&
        sessionSubscriptionNode != nil && sessionSubscriptionNode == (usingBackup ? designatedBackup : selectedSubscriptionNode)
    }

    private var canCheckBackup: Bool { !usingBackup && canMaintainNode }

    func considerBackup() {
        guard !checkingBackup, canCheckBackup, let backup = designatedBackup,
              failoverMonitor.beginCheck(pathHealth, now: Self.nowMilliseconds),
              catalogMatchesDisk, (try? file.load()) == configuration else { return }
        let id = UUID(), original = configuration, previous = sessionSubscriptionNode
        lastBackupCheckID = id
        checkingBackup = true
        backupTask = Task { [weak self] in
            guard let self else { return }
            let result = await self.measureBackup(backup)
            guard self.lastBackupCheckID == id, !Task.isCancelled else { return }
            self.checkingBackup = false
            self.lastBackupCheckID = nil
            self.backupTask = nil
            guard self.configuration == original, self.canCheckBackup,
                  self.sessionSubscriptionNode == previous, self.designatedBackup == backup,
                  NodeFailoverMonitor.isConfirmedFailure(self.pathHealth, now: Self.nowMilliseconds) else { return }
            guard result.outcome == .success, result.independentMilliseconds != nil else {
                self.show("备用节点未通过独立检测，保留当前连接。", error: true)
                self.considerNodeRenewal()
                return
            }
            do { try self.beginLineSwitch(to: original, node: backup, automatic: true) }
            catch { self.show(error.localizedDescription, error: true) }
        }
    }

    static var nowMilliseconds: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    func cancelBackupCheck() {
        backupTask?.cancel()
        lastBackupCheckID = nil
        backupTask = nil
        checkingBackup = false
    }
}
