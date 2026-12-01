import Foundation
import Observation
import OSLog

/// Looks for a newer DMG build in `DirectDistribution.feedURLs`. Does nothing
/// unless `DirectDistribution.isEnabled` (the App Store build never checks).
@MainActor
@Observable
final class DirectDistributionUpdater {
    static let shared = DirectDistributionUpdater()

    private(set) var availableUpdate: DirectDistributionUpdateFeed?
    private(set) var isChecking = false
    /// Set after a check that reached a feed, so Settings can say "up to date".
    private(set) var lastSuccessfulCheck: Date?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let session: URLSession
    @ObservationIgnored private let logger = Logger(subsystem: "com.leeberty.CoupleCalendar", category: "DirectUpdate")

    private static let lastCheckedKey = "directDistribution.lastCheckedAt"
    private static let dismissedBuildKey = "directDistribution.dismissedBuild"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: configuration)
    }

    var dismissedBuild: Int? {
        defaults.object(forKey: Self.dismissedBuildKey) as? Int
    }

    var shouldPrompt: Bool {
        DirectDistributionUpdatePolicy.shouldPrompt(update: availableUpdate, dismissedBuild: dismissedBuild)
    }

    func dismissPrompt() {
        guard let availableUpdate else { return }
        defaults.set(availableUpdate.build, forKey: Self.dismissedBuildKey)
    }

    /// `force` is the Settings button; otherwise at most one check per
    /// `DirectDistributionUpdatePolicy.checkInterval`.
    func check(force: Bool = false) async {
        guard DirectDistribution.isEnabled, !isChecking else { return }
        let now = Date()
        let lastChecked = defaults.object(forKey: Self.lastCheckedKey) as? Date
        guard force || availableUpdate == nil && DirectDistributionUpdatePolicy.shouldCheck(lastCheckedAt: lastChecked, now: now) else {
            return
        }
        isChecking = true
        defer { isChecking = false }

        guard let feed = await fetchFirstFeed() else { return }
        defaults.set(now, forKey: Self.lastCheckedKey)
        lastSuccessfulCheck = now
        availableUpdate = DirectDistributionUpdatePolicy.availableUpdate(
            feed: feed,
            currentBuild: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
            systemVersion: ProcessInfo.processInfo.operatingSystemVersion
        )
        logger.info("feed build \(feed.build, privacy: .public), update offered: \(self.availableUpdate != nil, privacy: .public)")
    }

    private func fetchFirstFeed() async -> DirectDistributionUpdateFeed? {
        for url in DirectDistribution.feedURLs {
            do {
                let (data, response) = try await session.data(from: url)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { continue }
                if let feed = DirectDistributionUpdatePolicy.decode(data) { return feed }
                logger.error("unusable feed at \(url.absoluteString, privacy: .public)")
            } catch {
                logger.error("feed \(url.absoluteString, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        return nil
    }
}
