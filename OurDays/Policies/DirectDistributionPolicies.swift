import Foundation

/// The Mac build that ships as a notarized DMG outside the Mac App Store
/// (`Scripts/release-mac-dmg.sh` archives with `DIRECT_DISTRIBUTION`). The App Store
/// updates every other build, so only this one looks for a newer version itself.
enum DirectDistribution {
    static var isEnabled: Bool {
        #if DIRECT_DISTRIBUTION && targetEnvironment(macCatalyst)
        true
        #else
        false
        #endif
    }

    /// The same `latest.json` is served by ourdays.cn (reachable in mainland China)
    /// and by the repository on GitHub; the first one that answers wins.
    static let feedURLs: [URL] = [
        URL(string: "https://ourdays.cn/mac/latest.json")!,
        URL(string: "https://raw.githubusercontent.com/BeenLi/OurDays/main/docs/site/mac/latest.json")!,
    ]

    /// Where a person goes to download by hand (the DMG and the release notes).
    static let releasesPageURL = URL(string: "https://github.com/BeenLi/OurDays/releases/latest")!
}

/// `docs/site/mac/latest.json`, written by `Scripts/release-mac-dmg.sh`.
struct DirectDistributionUpdateFeed: Codable, Equatable {
    /// CFBundleShortVersionString of the new build, e.g. "2.2".
    let version: String
    /// CFBundleVersion of the new build. Builds only ever go up, so this is what is compared.
    let build: Int
    let downloadURL: URL
    let releaseNotesURL: URL?
    let notesZh: String?
    let notesEn: String?
    /// e.g. "15.0"; nil means any macOS the app itself runs on.
    let minimumSystemVersion: String?
}

enum DirectDistributionUpdatePolicy {
    static let checkInterval: TimeInterval = 6 * 60 * 60

    /// Hosts a download link may point at. A tampered feed must not be able to
    /// send people to someone else's DMG.
    static let trustedDownloadHosts: Set<String> = [
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
        "ourdays.cn",
        "www.ourdays.cn",
    ]

    static func shouldCheck(lastCheckedAt: Date?, now: Date) -> Bool {
        guard let lastCheckedAt else { return true }
        return now.timeIntervalSince(lastCheckedAt) >= checkInterval || now < lastCheckedAt
    }

    static func decode(_ data: Data) -> DirectDistributionUpdateFeed? {
        guard let feed = try? JSONDecoder().decode(DirectDistributionUpdateFeed.self, from: data),
              isTrusted(feed.downloadURL),
              feed.build > 0,
              !feed.version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return feed
    }

    static func isTrusted(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased() else { return false }
        return trustedDownloadHosts.contains(host)
    }

    /// The update to offer, or nil when this build is current, the feed's build
    /// cannot run on this macOS, or the bundle has no numeric build.
    static func availableUpdate(
        feed: DirectDistributionUpdateFeed?,
        currentBuild: String?,
        systemVersion: OperatingSystemVersion
    ) -> DirectDistributionUpdateFeed? {
        guard let feed,
              let currentBuild = currentBuild.flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }),
              feed.build > currentBuild
        else { return nil }
        if let minimum = feed.minimumSystemVersion.flatMap(parseSystemVersion),
           !isAtLeast(systemVersion, minimum) {
            return nil
        }
        return feed
    }

    /// The launch alert shows once per new build; "Later" remembers the build so
    /// it waits for the next one. The Settings row always shows it.
    static func shouldPrompt(update: DirectDistributionUpdateFeed?, dismissedBuild: Int?) -> Bool {
        guard let update else { return false }
        guard let dismissedBuild else { return true }
        return update.build > dismissedBuild
    }

    static func notes(_ feed: DirectDistributionUpdateFeed, language: AppLanguage) -> String? {
        let preferred = language == .chinese ? feed.notesZh : feed.notesEn
        let fallback = language == .chinese ? feed.notesEn : feed.notesZh
        return [preferred, fallback]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
    }

    static func parseSystemVersion(_ text: String) -> OperatingSystemVersion? {
        let parts = text.split(separator: ".").map { Int($0) }
        guard !parts.isEmpty, parts.count <= 3, parts.allSatisfy({ $0 != nil }) else { return nil }
        let numbers = parts.compactMap { $0 } + Array(repeating: 0, count: 3 - parts.count)
        return OperatingSystemVersion(majorVersion: numbers[0], minorVersion: numbers[1], patchVersion: numbers[2])
    }

    static func isAtLeast(_ version: OperatingSystemVersion, _ minimum: OperatingSystemVersion) -> Bool {
        (version.majorVersion, version.minorVersion, version.patchVersion)
            >= (minimum.majorVersion, minimum.minorVersion, minimum.patchVersion)
    }
}
