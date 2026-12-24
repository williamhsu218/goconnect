import AppKit
import GoConnectCore

/// A fresh front-end login for every start. The upstream token and provider
/// credentials are never exposed to the UI, clipboard, or status file.
@MainActor
final class LocalProxyLogin {
    let password = UUID().uuidString.replacingOccurrences(of: "-", with: "")
    private var copied: (NSPasteboard, Int)?
    private var timeout: Task<Void, Never>?

    func copy(to board: NSPasteboard = .general) -> Bool {
        clearCopy()
        let item = NSPasteboardItem()
        guard item.setString(password, forType: .string),
              item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType")),
              item.setData(Data(), forType: .init("org.nspasteboard.TransientType")) else { return false }
        board.clearContents()
        guard board.writeObjects([item]) else { return false }
        copied = (board, board.changeCount)
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
            self?.clearCopy()
        }
        return true
    }

    func clearCopy() {
        timeout?.cancel()
        timeout = nil
        if let (board, count) = copied, board.changeCount == count { board.clearContents() }
        copied = nil
    }
}

/// Carry only the primary line's protected destinations. No gateway,
/// account, DNS server or company backend information is sent to this core.
struct LocalProxyCompanyScope: Encodable, Equatable {
    let mode: CompanyAccessMode
    let networks: [String]
    let domains: [String]

    init?(company: CompanyConnectionConfiguration, configuration: Configuration) throws {
        guard company.accessMode != .off, configuration.activeConnection.subscription != nil,
              company.primaryProfileID == configuration.activeProfileID else { return nil }
        // No secondary VPN will be started. Validate the destinations
        // independently of its saved credentials or gateway availability.
        var scope = company
        scope.accessMode = .direct
        let checked = try scope.validated(in: configuration)
        mode = company.accessMode
        networks = checked.networks
        domains = checked.domains
    }
}

extension AppStore {
    var canChangeProxyMode: Bool {
        !busy && !company.busy && !company.isRunning && !companyDraftOpen && !subscriptionWorking &&
        routingDraft == nil && !ruleSetEditorOpen && !ruleSetWorking && !switchInProgress && canWriteRouting
    }

    func setLocalProxyOnly(_ enabled: Bool) {
        guard enabled != localProxyOnly, canChangeProxyMode,
              let index = configuration.connections.firstIndex(where: { $0.id == configuration.activeProfileID }) else { return }
        var next = configuration
        next.connections[index].localProxyOnly = enabled
        do {
            try writeRouting(next)
            if phase == "failed" { phase = "idle" }
            message = nil
        } catch { show(error.localizedDescription, error: true) }
    }
}
