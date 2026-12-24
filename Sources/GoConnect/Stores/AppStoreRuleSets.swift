import Foundation
import GoConnectCore

/// A preview belongs to one editor and one line. A later download must not
/// apply to a different draft, even if its visible line name is unchanged.
struct RuleSetEditorTarget: Identifiable {
    enum Kind { case local, remote, preset(DomesticRuleSet), inspect }

    let id = UUID()
    let baseline: Configuration
    let draft: UUID?
    let kind: Kind
    let previous: DirectRuleSet?

    @MainActor
    init(store: AppStore, kind: Kind, previous: DirectRuleSet? = nil) {
        baseline = store.routingEditorConfiguration
        draft = store.routingDraft?.id
        self.kind = kind
        self.previous = previous
    }
}

extension AppStore {
    private func checkRuleEditor(_ target: RuleSetEditorTarget) throws {
        guard canWriteRouting, !switchInProgress, !subscriptionWorking, !companyDraftOpen,
              routingDraft?.id == target.draft, routingEditorConfiguration == target.baseline
        else { throw ConfigurationError.profileChanged }
        if FileManager.default.fileExists(atPath: file.url.path), try file.load() != configuration {
            throw ConfigurationError.profileChanged
        }
    }

    private func saveRuleLibrary(_ next: Configuration) throws {
        let previous = routingEditorConfiguration.ruleSets
        try next.validateRuleSets()
        try writeRouting(next)
        file.ruleSetCache.discard(previous, keeping: configuration.ruleSets + next.ruleSets)
    }

    func confirmRuleSet(_ preview: RuleSetImport, target: RuleSetEditorTarget, enable: Bool) throws {
        try checkRuleEditor(target)
        guard preview.previous == target.previous else { throw ConfigurationError.profileChanged }
        var next = target.baseline
        // Validate a growing list against its final subscribers. A user may
        // uncheck this line in the same preview that updates the shared copy.
        let wasEnabled = next.activeConnection.ruleSetIDs.contains(preview.record.id)
        if wasEnabled && !enable {
            try next.setRuleSet(preview.record.id, enabled: false)
        }
        try next.replaceRuleSet(preview.record, previous: preview.previous)
        if !wasEnabled && enable {
            try next.setRuleSet(preview.record.id, enabled: true)
        }
        try file.ruleSetCache.store(preview.data, for: preview.record)
        do { try saveRuleLibrary(next) }
        catch {
            file.ruleSetCache.discard([preview.record], keeping: configuration.ruleSets + target.baseline.ruleSets)
            throw error
        }
        show(routingDraft == nil ? "规则集已保存。引用它的线路下次连接时生效。" : "规则集已加入草稿，当前连接保持不变。")
    }

    func selectRuleSet(_ set: DirectRuleSet, enabled: Bool, profile: UUID) throws {
        let target = RuleSetEditorTarget(store: self, kind: .local, previous: set)
        try checkRuleEditor(target)
        var next = target.baseline
        guard profile == next.activeProfileID, next.ruleSets.contains(set) else { throw ConfigurationError.profileChanged }
        if enabled { _ = try file.ruleSetCache.read(set) }
        try next.setRuleSet(set.id, enabled: enabled)
        try saveRuleLibrary(next)
    }

    func deleteRuleSet(_ target: RuleSetEditorTarget) throws {
        try checkRuleEditor(target)
        guard let set = target.previous else { throw ConfigurationError.profileChanged }
        var next = target.baseline
        try next.removeRuleSet(set)
        try saveRuleLibrary(next)
    }
}
