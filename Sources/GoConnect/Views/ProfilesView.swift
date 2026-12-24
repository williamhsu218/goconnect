import SwiftUI
import GoConnectCore

struct ProfilesView: View {
    @Bindable var store: AppStore
    @State private var searchText = ""
    @State private var deleting: SavedConnection?
    @State private var selectedProfileID: UUID?
    @State private var pendingProfileSwitch: UUID?
    @State private var pendingNewProfile = false
    @State private var pendingDuplicateProfile: UUID?
    @State private var pendingUseProfile: UUID?

    private var filteredConnections: [SavedConnection] {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return store.configuration.connections }
        return store.configuration.connections.filter { conn in
            conn.displayName.localizedCaseInsensitiveContains(trimmed) ||
            conn.profile.server.localizedCaseInsensitiveContains(trimmed) ||
            (conn.subscription?.nodeName.localizedCaseInsensitiveContains(trimmed) == true) ||
            conn.connectionSummary.localizedCaseInsensitiveContains(trimmed)
        }
    }

    private var newDraftID: UUID? {
        guard let draft = store.profileDraft, draft.isNew else { return nil }
        return draft.id
    }

    private var editingBlocked: Bool { store.routingDraft != nil || store.switchInProgress }

    var body: some View {
        HSplitView {
            masterPane
                .frame(minWidth: 220, idealWidth: 240, maxWidth: 300)
                .disabled(editingBlocked)
            detailPane
                .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear {
            ensureProfileSelected()
        }
        .onChange(of: editingBlocked) { _, blocked in
            if !blocked { ensureProfileSelected() }
        }
        .onChange(of: store.profileDraft == nil) { _, isNil in
            if isNil {
                handleDraftBecameNil()
            }
        }
        .onChange(of: store.profileDraft?.id) { _, newID in
            if let newID {
                selectedProfileID = newID
            }
        }
        .onChange(of: store.discardProfileChangesRequested) { _, requested in
            if !requested && store.profileDraft != nil {
                pendingProfileSwitch = nil
                pendingNewProfile = false
                pendingDuplicateProfile = nil
                pendingUseProfile = nil
            }
        }
        .confirmationDialog(
            "删除这条线路？",
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            presenting: deleting
        ) { connection in
            Button("删除线路", role: .destructive) {
                store.deleteProfile(connection.id)
                deleting = nil
            }
            Button("取消", role: .cancel) {
                deleting = nil
            }
        } message: { connection in
            let discardsDraft = store.profileDraft?.id == connection.id && store.profileDraftHasChanges
            Text("将删除“\(connection.displayName)”及其保存的密码。" + (discardsDraft ? "这条线路未保存的更改也会丢弃。" : ""))
        }
    }

    private var masterPane: some View {
        VStack(spacing: 0) {
            // Header
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("线路配置")
                            .font(.headline)
                        Text("\(store.configuration.connections.count) 条已保存线路")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("新建线路", systemImage: "plus") { createNewProfile() }
                        .labelStyle(.iconOnly)
                        .appActionStyle()
                        .disabled(!store.canCreateProfile)
                        .help("新建线路")
                }

                InlineSearchField(prompt: "搜索线路", text: $searchText)

                if store.busy && !editingBlocked {
                    HStack(spacing: 6) {
                        Image(systemName: "info.circle")
                            .font(.system(size: 11))
                        Text("当前线路连接中，仍可查看与编辑其它线路。")
                            .font(.caption2)
                    }
                    .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 16)
            .padding(.bottom, 10)

            Divider()

            // List of profile cards
            ScrollViewReader { proxy in
              List(selection: Binding<UUID?>(get: { selectedProfileID }, set: { id in
                if let id { selectProfileItem(id) }
            })) {
                    if let draft = store.profileDraft, draft.isNew {
                        newDraftCard(draft: draft).tag(draft.id)
                    }

                    if filteredConnections.isEmpty {
                        ContentUnavailableView.search(text: searchText)
                    }
                    ForEach(filteredConnections) { connection in
                        ProfileMasterCard(
                            connection: connection,
                            isSelected: selectedProfileID == connection.id && store.profileDraft?.isNew != true,
                            isActive: connection.id == store.configuration.activeProfileID,
                            isBusy: store.busy,
                            onUse: {
                                useProfileForConnection(connection.id)
                            },
                            onDuplicate: {
                                duplicateProfile(connection.id)
                            },
                            onDelete: {
                                requestDeleteProfile(connection)
                            },
                            canDelete: (!store.busy || connection.id != store.configuration.activeProfileID) && store.configuration.connections.count > 1 && store.configurationReadable
                        )
                        .tag(connection.id)
                        .id(connection.id)
                    }
            }
            // Recreate the native list when a draft enters or leaves; macOS can
            // otherwise keep the inserted row at its default single-line height.
            .id(newDraftID)
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .task(id: selectedProfileID) {
                await Task.yield()
                if let selectedProfileID {
                    proxy.scrollTo(selectedProfileID, anchor: .center)
                }
            }
            }
        }
    }

    private func newDraftCard(draft: ConnectionDraft) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "plus.circle.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(AppTheme.accent)
                Text(draft.connection.profile.name.isEmpty ? "新建线路" : draft.connection.displayName)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Spacer()
                StatusPill(title: "新草稿", symbol: "sparkles", color: AppTheme.accent)
            }
            Text(draft.connection.profile.server.isEmpty ? "尚未配置服务器" : draft.connection.profile.server)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        // Preserve both lines when the native list measures the draft card.
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .id(draft.id)
        .background(
            RoundedRectangle(cornerRadius: AppTheme.itemRadius, style: .continuous)
                .fill(AppTheme.selectedBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.itemRadius, style: .continuous)
                .strokeBorder(AppTheme.accent.opacity(0.45), lineWidth: 1.5)
        )
        .accessibilityElement(children: .combine)
    }

    private var detailPane: some View {
        Group {
            if editingBlocked {
                ContentUnavailableView(
                    store.switchInProgress ? "正在重连" : "正在编辑分流草稿",
                    systemImage: store.switchInProgress ? "arrow.triangle.2.circlepath" : "square.and.pencil",
                    description: Text(store.switchInProgress ? "重连结束后可以编辑线路。" : "请先应用或放弃草稿，再编辑线路。")
                )
            } else if let draft = store.profileDraft {
                ProfileEditorView(
                    store: store,
                    draft: Binding(
                        get: {
                            if let current = store.profileDraft, current.id == draft.id { return current }
                            return draft
                        },
                        set: { updated in
                            if store.profileDraft?.id == draft.id { store.profileDraft = updated }
                        }
                    )
                )
                .id(draft.id)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "server.rack")
                        .font(.system(size: 38))
                        .foregroundStyle(.tertiary)
                    Text("请选择或新建一条线路")
                        .font(.headline)
                        .foregroundStyle(.secondary)
                    Button("加载当前线路") {
                        ensureProfileSelected()
                    }
                    .appActionStyle()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func ensureProfileSelected() {
        guard store.page == .profiles, !editingBlocked else { return }
        guard store.profileDraft == nil else {
            selectedProfileID = store.profileDraft?.id
            return
        }
        let targetID: UUID
        if let currentSelected = selectedProfileID, store.configuration.connections.contains(where: { $0.id == currentSelected }) {
            targetID = currentSelected
        } else if store.configuration.connections.contains(where: { $0.id == store.configuration.activeProfileID }) {
            targetID = store.configuration.activeProfileID
        } else if let first = store.configuration.connections.first {
            targetID = first.id
        } else {
            return
        }
        selectedProfileID = targetID
        store.beginEditingProfile(targetID, preservingMessage: true)
    }

    private func handleDraftBecameNil() {
        guard store.page == .profiles else { return }
        if let switchID = pendingProfileSwitch {
            pendingProfileSwitch = nil
            selectedProfileID = switchID
            store.beginEditingProfile(switchID)
            return
        }
        if pendingNewProfile {
            pendingNewProfile = false
            store.beginNewProfile()
            selectedProfileID = store.profileDraft?.id
            return
        }
        if let dupID = pendingDuplicateProfile {
            pendingDuplicateProfile = nil
            store.beginNewProfile(copying: dupID)
            selectedProfileID = store.profileDraft?.id
            return
        }
        if let useID = pendingUseProfile {
            pendingUseProfile = nil
            store.selectProfile(useID)
            store.page = .connection
            return
        }
        ensureProfileSelected()
    }

    private func selectProfileItem(_ id: UUID) {
        guard id != store.profileDraft?.id else { return }
        if store.profileDraftHasChanges {
            pendingProfileSwitch = id
            store.cancelProfileEditing()
        } else {
            selectedProfileID = id
            store.closeProfileEditor()
            store.beginEditingProfile(id)
        }
    }

    private func createNewProfile() {
        guard store.canCreateProfile else { return }
        if store.profileDraftHasChanges {
            pendingNewProfile = true
            store.cancelProfileEditing()
        } else {
            store.beginNewProfile()
            selectedProfileID = store.profileDraft?.id
        }
    }

    private func useProfileForConnection(_ id: UUID) {
        guard !store.busy else { return }
        if store.profileDraftHasChanges {
            pendingUseProfile = id
            store.cancelProfileEditing()
        } else {
            store.closeProfileEditor()
            store.selectProfile(id)
            store.page = .connection
        }
    }

    private func duplicateProfile(_ id: UUID) {
        guard store.canCreateProfile else { return }
        if store.profileDraftHasChanges {
            pendingDuplicateProfile = id
            store.cancelProfileEditing()
        } else {
            store.beginNewProfile(copying: id)
            selectedProfileID = store.profileDraft?.id
        }
    }

    private func requestDeleteProfile(_ connection: SavedConnection) {
        deleting = connection
    }
}

private struct ProfileMasterCard: View {
    let connection: SavedConnection
    let isSelected: Bool
    let isActive: Bool
    let isBusy: Bool
    let onUse: () -> Void
    let onDuplicate: () -> Void
    let onDelete: () -> Void
    let canDelete: Bool
    private var inUse: Bool { isActive && isBusy }

    private var ruleSummary: String {
        let manual = "\(connection.directDomains.count) 条"
        if !connection.ruleSetIDs.isEmpty { return "手动 \(manual) · \(connection.ruleSetIDs.count) 组" }
        if connection.localProxyOnly { return "手动 \(manual)" }
        return "\(manual)规则 · \(connection.excludedApplications.count) 个直连"
    }

    private var subtitleText: String {
        if let sub = connection.subscription {
            return "订阅 · \(sub.nodeName)"
        }
        if connection.profile.server.isEmpty {
            return "未配置服务器"
        }
        return connection.profile.server
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: connection.subscription != nil ? "arrow.triangle.swap" : "network")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 18)

                    Text(connection.displayName)
                        .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .help(connection.displayName)

                    Spacer()

                    if isActive {
                        StatusPill(
                            title: inUse ? "使用中" : "当前",
                            symbol: inUse ? "network" : "checkmark",
                            color: inUse ? AppTheme.success : AppTheme.accent
                        )
                    }
                }

                Text(subtitleText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                HStack(spacing: 6) {
                    if connection.localProxyOnly { Text("仅本机代理").font(.caption).foregroundStyle(.secondary) }
                    else { ModeBadge(mode: connection.routingMode) }
                    Spacer()
                    Text(ruleSummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help(ruleSummary)
                }
            }
            .padding(.vertical, 7)
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
        .contextMenu {
            Button("用于连接") {
                onUse()
            }
            .disabled(isBusy || isActive)

            Button("复制线路…") {
                onDuplicate()
            }

            Divider()

            Button("删除线路…", role: .destructive) {
                onDelete()
            }
            .disabled(inUse || !canDelete)
        }
    }
}
