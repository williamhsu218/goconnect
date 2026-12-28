import Foundation
import GoConnectCore

/// These values are never used to drive the active route. A listed node can
/// change under the same display name, so capture its identity at selection.
struct RoutingDraft: Identifiable, Equatable {
    let id = UUID()
    let original: Configuration
    var proposed: Configuration
    var nodeKey: String?
    var returnToPrimary = false
    var hasChanges: Bool { proposed != original || returnToPrimary }
    var changesNode: Bool {
        returnToPrimary || proposed.activeProfileID != original.activeProfileID ||
        proposed.activeConnection.subscription != original.activeConnection.subscription
    }
    var changesRules: Bool {
        let a = original.activeConnection, b = proposed.activeConnection
        return a.applications != b.applications || a.excludedApplications != b.excludedApplications ||
            a.routingMode != b.routingMode || a.directAppDNS != b.directAppDNS || a.directDomains != b.directDomains ||
            a.ruleSetIDs != b.ruleSetIDs || original.ruleSets != proposed.ruleSets
    }
}

extension AppStore {
    var routingEditorConfiguration: Configuration { routingDraft?.proposed ?? configuration }

    var canBeginRoutingDraft: Bool {
        phase == "connected" && !testOnly && !localProxyOnly && !networkRecoveryActive && !recoveryRequired &&
        !networkService.working && !updateOperationBlocked && !passwordRequested && !subscriptionWorking &&
        !nodeLatency.isRunning && !checkingBackup && !nodeRecovery.pending && profileDraft == nil && !companyDraftOpen &&
        configurationReadable && !protectsCompanyProfile(configuration.activeProfileID)
    }

    var canWriteRouting: Bool {
        guard configurationReadable, !updateOperationBlocked, !networkRecoveryActive, !recoveryRequired,
              !protectsCompanyProfile(configuration.activeProfileID), profileDraft == nil else { return false }
        if let draft = routingDraft {
            return draft.original == configuration && (canBeginRoutingDraft || !busy)
        }
        return !busy
    }

    func beginRoutingDraft() {
        guard routingDraft == nil, canBeginRoutingDraft else { return }
        routingDraft = RoutingDraft(original: configuration, proposed: configuration,
                                    nodeKey: selectedNodeKey(in: configuration))
        message = nil
    }

    func discardRoutingDraft() {
        guard !switchInProgress else { return }
        reviewingRoutingDraft = false
        if let draft = routingDraft { file.ruleSetCache.discard(draft.proposed.ruleSets, keeping: configuration.ruleSets) }
        routingDraft = nil
        message = nil
    }

    func updateRoutingMode(_ mode: RoutingMode) {
        guard canWriteRouting else { return }
        var value = routingEditorConfiguration
        value.routingMode = mode
        do { try writeRouting(value) }
        catch { show(error.localizedDescription, error: true) }
    }

    func updateDirectAppDNS(_ enabled: Bool) {
        guard canWriteRouting else { return }
        var value = routingEditorConfiguration
        guard value.routingMode == .global, let index = value.connections.firstIndex(where: { $0.id == value.activeProfileID }) else { return }
        value.connections[index].directAppDNS = enabled
        do { try writeRouting(value) }
        catch { show(error.localizedDescription, error: true) }
    }

    func writeRouting(_ candidate: Configuration) throws {
        guard canWriteRouting, candidate.activeProfileID == routingEditorConfiguration.activeProfileID else {
            throw ConfigurationError.profileChanged
        }
        if var draft = routingDraft {
            draft.proposed = candidate
            routingDraft = draft
        } else {
            try file.save(candidate)
            configuration = candidate
        }
    }

    func selectedNodeKey(in value: Configuration) -> String? {
        guard let selection = value.activeConnection.subscription,
              let node = subscriptions.first(where: { $0.id == selection.subscriptionID })?.node(for: selection) else { return nil }
        return NodeLatencyStore.key(node, subscriptionID: selection.subscriptionID)
    }

    func stageSavedLine(_ id: UUID) {
        guard canBeginRoutingDraft, routingDraft == nil, configuration.activeProfileID != id,
              !protectsCompanyProfile(id) else { return }
        do {
            var next = configuration
            try next.select(id)
            let key = selectedNodeKey(in: next)
            if next.activeConnection.subscription != nil && key == nil {
                throw CompanyConnectionError.invalid("找不到这条线路的节点，请在订阅管理中重新选择。")
            }
            routingDraft = RoutingDraft(original: configuration, proposed: next, nodeKey: key)
            reviewingRoutingDraft = true
        } catch { show(error.localizedDescription, error: true) }
    }

    func stageNode(_ node: SubscriptionNode, in item: Subscription) {
        guard canBeginRoutingDraft, let current = subscriptions.first(where: { $0.id == item.id }),
              current.payload.nodes.contains(node) else {
            show("当前无法切换，请确认连接和节点列表。", error: true)
            return
        }
        let original = configuration
        var draft = routingDraft ?? RoutingDraft(original: original, proposed: original)
        if draft.original != original {
            show(ConfigurationError.profileChanged.localizedDescription, error: true)
            return
        }
        let sameLibrary = draft.proposed.activeConnection.subscription?.subscriptionID == item.id
        if !sameLibrary && draft.hasChanges {
            show("请先应用或放弃当前草稿，再切换其他订阅。", error: true)
            return
        }
        do {
            draft.proposed = try configurationSelecting(node, in: current, startingFrom: sameLibrary ? draft.proposed : original)
            draft.returnToPrimary = usingBackup && draft.proposed.activeConnection.subscription == original.activeConnection.subscription
            draft.nodeKey = NodeLatencyStore.key(node, subscriptionID: current.id)
            routingDraft = draft
            reviewingRoutingDraft = true
        } catch { show(error.localizedDescription, error: true) }
    }

    /// Re-read both the saved configuration and the live catalog before a
    /// destructive handoff. No secrets, profile credentials or history are copied.
    func validatedDraft(_ draft: RoutingDraft) throws -> SubscriptionNode? {
        guard draft.original == configuration, routingDraft == draft, draft.hasChanges,
              configurationReadable, !updateOperationBlocked, !recoveryRequired,
              !nodeLatency.isRunning, !subscriptionWorking, !networkService.working,
              profileDraft == nil, !companyDraftOpen, !networkRecoveryActive,
              try file.load() == draft.original else { throw ConfigurationError.profileChanged }
        let next = draft.proposed
        try next.validateRuleSets()
        guard next.connections.contains(where: { $0.id == next.activeProfileID }),
              try DomainRule.validated(next.directDomains) == next.directDomains,
              next.applications.count <= 256, next.excludedApplications.count <= 256 else {
            throw ConfigurationError.invalidProfiles
        }
        let line = next.activeConnection
        if draft.original.activeConnection.subscription != nil || line.subscription != nil {
            guard catalogMatchesDisk else { throw ConfigurationError.profileChanged }
        }
        guard let selection = line.subscription else {
            // A routing edit may only select an existing, unchanged gateway.
            guard let saved = draft.original.connections.first(where: { $0.id == line.id }),
                  saved.subscription == nil, saved.profile == line.profile else {
                throw ConfigurationError.profileChanged
            }
            _ = try line.profile.validatedServer()
            return nil
        }
        guard subscriptionsReadable, let source = subscriptions.first(where: { $0.id == selection.subscriptionID }),
              let node = source.node(for: selection),
              !draft.changesNode || source.payload.nodes.contains(node),
              draft.nodeKey == NodeLatencyStore.key(node, subscriptionID: selection.subscriptionID) else {
            throw CompanyConnectionError.invalid("节点已更新或移除，请重新选择。")
        }
        return node
    }

    func applyRoutingDraft(_ draft: RoutingDraft, reconnectPassword: String = "", targetPassword: String = "") {
        do {
            let node = try validatedDraft(draft)
            if !busy {
                _ = try file.ruleSetCache.snapshot(for: draft.proposed)
                try file.save(draft.proposed)
                configuration = draft.proposed
                file.ruleSetCache.discard(draft.original.ruleSets, keeping: configuration.ruleSets)
                if draft.changesNode { password = ""; resetApplicationListFilters() }
                discardRoutingDraft()
                pruneRetainedSubscriptionNodes(for: configuration)
                show("更改已保存，下次连接生效。")
                return
            }
            guard canBeginRoutingDraft else { throw ConfigurationError.profileChanged }
            let target = draft.changesNode ? node : sessionSubscriptionNode
            try beginLineSwitch(to: draft.proposed, node: target, automatic: false,
                                reconnectPassword: reconnectPassword, targetPassword: targetPassword)
            reviewingRoutingDraft = false
        } catch {
            reviewingRoutingDraft = false
            show(error.localizedDescription, error: true)
        }
    }
}
