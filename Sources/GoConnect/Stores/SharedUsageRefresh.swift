import Foundation
import Observation

enum SharedUsageInterval: Int, CaseIterable {
    case off = 0, minute = 1, five = 5, ten = 10, fifteen = 15, thirty = 30, hour = 60

    var label: String { self == .off ? "关闭" : "每 \(rawValue) 分钟" }
    var seconds: TimeInterval { TimeInterval(rawValue * 60) }
}

/// The application timer drives this even when the main window is closed.
/// This operation never imports nodes or takes ownership of a VPN session.
@MainActor @Observable
final class SharedUsageRefresh {
    static let preferenceKey = "SharedUsageRefreshMinutes"
    typealias Fetch = @MainActor (URLRequest) async throws -> String
    private let defaults: UserDefaults?
    private let fetch: Fetch
    private(set) var interval: SharedUsageInterval
    private(set) var failedSourceID: UUID?
    @ObservationIgnored private var nextCheck = Date.distantPast
    @ObservationIgnored private(set) var pending: Task<Void, Never>?

    init(defaults: UserDefaults?, fetch: Fetch? = nil) {
        self.defaults = defaults
        self.fetch = fetch ?? Self.readUsage
        interval = SharedUsageInterval(rawValue: defaults?.integer(forKey: Self.preferenceKey) ?? 0) ?? .off
    }

    func select(_ value: SharedUsageInterval) {
        guard interval != value else { return }
        cancel()
        interval = value
        defaults?.set(value.rawValue, forKey: Self.preferenceKey)
    }

    func cancel() {
        pending?.cancel()
        pending = nil
        failedSourceID = nil
        nextCheck = .distantPast
    }

    private func canRefresh(_ store: AppStore) -> Bool {
        store.configurationReadable && store.subscriptionsReadable &&
        !store.subscriptionWorking && !store.updateOperationBlocked && !store.switchInProgress &&
        !store.checkingBackup && !store.nodeRecovery.pending && !store.nodeLatency.isRunning &&
        !store.networkService.working && !store.networkRecoveryActive && !store.recoveryRequired &&
        ["idle", "connected", "failed"].contains(store.phase)
    }

    func tick(_ store: AppStore, now: Date = Date()) {
        guard interval != .off, pending == nil else { return }
        let remaining = nextCheck.timeIntervalSince(now)
        guard remaining <= 0 || remaining > interval.seconds else { return }
        nextCheck = now.addingTimeInterval(5)
        guard canRefresh(store), let source = store.homeUsageSubscription else { return }
        let age = now.timeIntervalSince1970 - Double(source.payload.usageTimestamp)
        if age >= 0 && age < interval.seconds {
            nextCheck = now.addingTimeInterval(interval.seconds - age)
            return
        }
        nextCheck = now.addingTimeInterval(interval.seconds)
        guard let url = URL(string: source.payload.url), url.scheme == "https",
              url.host?.isEmpty == false, url.user == nil, url.password == nil,
              store.catalogMatchesDisk else { return }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = "HEAD"
        request.setValue("clash-verge/v2.5.2", forHTTPHeaderField: "User-Agent")
        let profile = store.configuration.activeProfileID
        pending = Task { [weak self, weak store, fetch] in
            guard !Task.isCancelled else { return }
            let header = try? await fetch(request)
            // A cancelled request must not clear or overwrite a newer refresh.
            guard !Task.isCancelled, let self else { return }
            defer { pending = nil }
            guard let store, canRefresh(store), profile == store.configuration.activeProfileID,
                  store.homeUsageSubscription == source, store.catalogMatchesDisk,
                  let index = store.subscriptions.firstIndex(where: { $0.id == source.id }) else { return }
            var next = store.subscriptions
            guard let header, next[index].applySharedUsage(header, at: now),
                  (try? store.subscriptionFile.save(next)) != nil else {
                failedSourceID = source.id
                return
            }
            store.subscriptions = next
            failedSourceID = nil
        }
    }

    private static func readUsage(_ request: URLRequest) async throws -> String {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 15
        let session = URLSession(configuration: config, delegate: RelayNoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let header = http.value(forHTTPHeaderField: "subscription-userinfo") else {
            throw URLError(.badServerResponse)
        }
        return header
    }
}
