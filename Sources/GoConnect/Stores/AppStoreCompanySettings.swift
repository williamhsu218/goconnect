import Foundation
import GoConnectCore

extension AppStore {
    /// Keep controls visible throughout authentication, teardown and quarantine.
    var showsCompanyConnection: Bool {
        companyConfiguration.accessMode != .off || hasCompanyScope || company.isRunning || company.busy
    }

    // Online selections belong to this primary session. The saved default and
    // the company's reserved networks, DNS and domains are never rewritten.
    var selectedCompanyProfileID: UUID? { sessionCompanyProfileID ?? companyConfiguration.companyProfileID }

    var companyLines: [SavedConnection] {
        configuration.connections.filter { $0.id != configuration.activeProfileID && $0.subscription == nil }
    }

    var selectedCompanyLine: SavedConnection? {
        companyLines.first { $0.id == selectedCompanyProfileID }
    }

    func protectsCompanyProfile(_ id: UUID) -> Bool {
        id == company?.activeProfileID || (busy && (companyConfiguration.enabled || hasCompanyScope || companyReservation != nil) &&
            (id == companyConfiguration.companyProfileID || id == sessionCompanyProfileID))
    }

    var hasCompanySession: Bool {
        hasCompanyAccessSession && companyAccessMode == .vpn
    }

    var companyControlsReady: Bool {
        hasCompanyAccessSession && phase == "connected" && !testOnly && !recoveryRequired && !networkRecoveryActive && !nodeRecovery.pending &&
            !networkService.working && !passwordRequested && !updateOperationBlocked &&
            configurationReadable && companyConfigurationReadable && profileDraft == nil && !companyDraftOpen &&
            routeSnapshot?.state == "ready"
    }

    private var companyRouteReady: Bool {
        guard companyControlsReady, hasCompanySession, companyAccessChange == nil, let state = routeSnapshot?.company,
              let port = state.proxyPort, port != 0, state.proxyToken?.isEmpty == false else { return false }
        if company.phase == "connected" {
            return state.state == "active" && UUID(uuidString: state.generation) == company.generation
        }
        return ["blocked", "failed"].contains(state.state)
    }

    var canSelectCompanyLine: Bool {
        companyRouteReady && !company.busy && (!company.isRunning || company.phase == "connected")
    }

    func isReservedCompanyLine(_ line: SavedConnection) -> Bool {
        guard let reservation = companyReservation, let token = routeSnapshot?.company?.proxyToken else { return false }
        return (try? CompanyGatewayResolver.proxyToken(for: line.profile, in: reservation, defaultToken: token)) != nil
    }

    func selectCompanyLine(_ id: UUID) {
        guard canSelectCompanyLine, let line = companyLines.first(where: { $0.id == id }),
              isReservedCompanyLine(line) else { return }
        sessionCompanyProfileID = id
    }

    /// Also rechecked when the password is submitted and after old-route cleanup.
    func companyLineIsReady(_ profile: VPNProfile) -> Bool {
        guard companyRouteReady, let line = selectedCompanyLine, line.profile == profile,
              isReservedCompanyLine(line), let reservation = companyReservation else { return false }
        var value = companyConfiguration
        value.accessMode = .vpn
        value.companyProfileID = profile.id
        guard let checked = try? value.validated(in: configuration) else { return false }
        return checked.networks == reservation.networks && checked.domains == reservation.domains &&
            checked.dnsServers == reservation.dnsServers
    }

    var canConnectCompany: Bool {
        guard !Product.isIsolatedTestApp, canSelectCompanyLine, let line = selectedCompanyLine,
              line.id != company.activeProfileID else { return false }
        return companyLineIsReady(line.profile)
    }

    func connectCompany() {
        guard canConnectCompany, let line = selectedCompanyLine else { return }
        if company.phase == "connected" {
            company.requestSwitch(to: line.profile)
        } else {
            company.connect(profile: line.profile, primaryReady: phase == "connected",
                            controllerReserved: hasCompanySession, updateBlocked: updateOperationBlocked)
        }
    }

    var canSaveCompanyConnectionSettings: Bool {
        configurationReadable && companyConfigurationReadable && !busy &&
            !company.isRunning && !company.busy && profileDraft == nil && routingDraft == nil && !updateOperationBlocked
    }

    var canEditCompanyConnectionSettings: Bool {
        canSaveCompanyConnectionSettings && !companyDraftOpen
    }

    var companyConnectionSettingsReadOnlyReason: String? {
        if !configurationReadable || !companyConfigurationReadable {
            return "配置无法读取，请在诊断页查看配置文件。"
        }
        if updateOperationBlocked {
            return "正在准备安装更新，完成后可调整。"
        }
        if hasCompanyAccessSession {
            return "在线切换只影响本次主连接。断开主线路后可编辑默认方式、网段和 DNS。"
        }
        if busy || company.isRunning || company.busy {
            return "请先断开主、副连接，再调整此功能。"
        }
        if profileDraft != nil {
            return "请先完成或关闭线路配置编辑，再调整此功能。"
        }
        if companyDraftOpen {
            return "公司副连接设置窗口已打开。"
        }
        return nil
    }

    func disableCompanyConnection() throws {
        guard canEditCompanyConnectionSettings else {
            throw CompanyConnectionError.invalid("请先结束连接、配置编辑或更新，再关闭公司副连接。")
        }
        var value = companyConfiguration
        value.accessMode = .off
        try companyFile.save(value)
        companyLocalApproval = []
        companyAccessIssue = nil
        companyConfiguration = value
    }
}
