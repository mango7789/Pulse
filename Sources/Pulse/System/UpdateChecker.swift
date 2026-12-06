import AppKit
import Foundation

/// Lightweight, zero-dependency GitHub Releases update checker for Pulse.
/// Uses an ephemeral URLSession (no disk cache) and 24-hour throttling with zero background timers,
/// so idle wakeup and memory overhead stay strictly zero.
@MainActor
final class UpdateChecker: ObservableObject {
    static let shared = UpdateChecker()

    enum Status: Equatable {
        case idle
        case checking
        case upToDate
        case available(version: String, releaseURL: URL, downloadURL: URL?)
        case failed(String)
    }

    @Published private(set) var status: Status = .idle

    var availableVersion: String? {
        if case .available(let version, _, _) = status {
            return version
        }
        return nil
    }

    let currentVersion: String

    private nonisolated static let latestReleaseAPI = URL(string: "https://api.github.com/repos/mango7789/Pulse/releases/latest")!
    private nonisolated static let releasesFallbackURL = URL(string: "https://github.com/mango7789/Pulse/releases/latest")!
    private static let lastCheckEpochKey = "pulse.lastUpdateCheckEpoch"
    private static let autoCheckInterval: TimeInterval = 24 * 60 * 60

    private var activeTask: Task<Void, Never>?
    private var resetWorkItem: DispatchWorkItem?
    private var startupScheduled = false

    private struct GitHubRelease: Decodable {
        struct Asset: Decodable {
            let name: String
            let browserDownloadURL: String

            enum CodingKeys: String, CodingKey {
                case name
                case browserDownloadURL = "browser_download_url"
            }
        }

        let tagName: String
        let htmlURL: String
        let draft: Bool?
        let prerelease: Bool?
        let assets: [Asset]?

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case htmlURL = "html_url"
            case draft
            case prerelease
            case assets
        }
    }

    private init() {
        let raw = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.currentVersion = trimmed.isEmpty ? "1.0.0" : trimmed
    }

    /// One-shot delayed check after launch (no recurring timer).
    func scheduleStartupCheckIfNeeded(autoCheckEnabled: Bool) {
        guard autoCheckEnabled, !startupScheduled else { return }
        startupScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.0) { [weak self] in
            MainActor.assumeIsolated {
                self?.checkIfDue(autoCheckEnabled: PulseConfigStore.shared.config.general.autoCheckUpdates)
            }
        }
    }

    /// Opportunistically checks when the user opens Pulse if 24h have elapsed since the last check.
    func checkIfDue(autoCheckEnabled: Bool) {
        guard autoCheckEnabled else { return }
        if case .checking = status { return }
        let last = UserDefaults.standard.double(forKey: Self.lastCheckEpochKey)
        let now = Date().timeIntervalSince1970
        guard now - last >= Self.autoCheckInterval else { return }
        checkNow(manual: false)
    }

    func checkNow(manual: Bool) {
        activeTask?.cancel()
        resetWorkItem?.cancel()
        resetWorkItem = nil
        if manual {
            status = .checking
        }
        let current = currentVersion
        activeTask = Task { [weak self] in
            let outcome = await Self.fetchLatestRelease(currentVersion: current)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self else { return }
                self.activeTask = nil
                switch outcome {
                case .available(let version, let releaseURL, let downloadURL):
                    UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastCheckEpochKey)
                    self.status = .available(version: version, releaseURL: releaseURL, downloadURL: downloadURL)
                case .upToDate:
                    UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastCheckEpochKey)
                    if manual {
                        self.status = .upToDate
                        let work = DispatchWorkItem { [weak self] in
                            MainActor.assumeIsolated {
                                if case .upToDate = self?.status {
                                    self?.status = .idle
                                }
                            }
                        }
                        self.resetWorkItem = work
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: work)
                    } else {
                        self.status = .idle
                    }
                case .failed(let message):
                    if manual {
                        self.status = .failed(message)
                    } else if case .checking = self.status {
                        self.status = .idle
                    }
                }
            }
        }
    }

    func openDownload() {
        switch status {
        case .available(_, let releaseURL, let downloadURL):
            NSWorkspace.shared.open(downloadURL ?? releaseURL)
        default:
            NSWorkspace.shared.open(Self.releasesFallbackURL)
        }
    }

    func openReleasePage() {
        switch status {
        case .available(_, let releaseURL, _):
            NSWorkspace.shared.open(releaseURL)
        default:
            NSWorkspace.shared.open(Self.releasesFallbackURL)
        }
    }

    // MARK: - Networking & SemVer Comparison

    private enum FetchOutcome: Sendable {
        case available(version: String, releaseURL: URL, downloadURL: URL?)
        case upToDate
        case failed(String)
    }

    private nonisolated static func fetchLatestRelease(currentVersion: String) async -> FetchOutcome {
        var req = URLRequest(url: latestReleaseAPI)
        req.timeoutInterval = 10.0
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("Pulse/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10.0
        cfg.timeoutIntervalForResource = 12.0
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }

        do {
            let (data, response) = try await session.data(for: req)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                return .failed("HTTP \(http.statusCode)")
            }
            let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
            if release.draft == true || release.prerelease == true {
                return .upToDate
            }
            let latestVersion = normalizeVersion(release.tagName)
            guard !latestVersion.isEmpty else { return .failed("版本解析失败") }

            if isNewerVersion(latestVersion, than: normalizeVersion(currentVersion)) {
                let releaseURL = URL(string: release.htmlURL) ?? releasesFallbackURL
                let preferredAsset = release.assets?.first(where: { $0.name.lowercased().hasSuffix(".dmg") })
                    ?? release.assets?.first(where: { $0.name.lowercased().hasSuffix(".zip") })
                let downloadURL = preferredAsset.flatMap { URL(string: $0.browserDownloadURL) }
                return .available(version: latestVersion, releaseURL: releaseURL, downloadURL: downloadURL)
            }
            return .upToDate
        } catch is CancellationError {
            return .failed("已取消")
        } catch {
            return .failed("网络不可用")
        }
    }

    nonisolated static func normalizeVersion(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") || s.hasPrefix("V") {
            s.removeFirst()
        }
        if let dash = s.firstIndex(of: "-") {
            s = String(s[..<dash])
        }
        return s
    }

    nonisolated static func isNewerVersion(_ candidate: String, than current: String) -> Bool {
        let lhs = candidate.split(separator: ".").map { Int($0) ?? 0 }
        let rhs = current.split(separator: ".").map { Int($0) ?? 0 }
        let count = max(lhs.count, rhs.count)
        for i in 0..<count {
            let a = i < lhs.count ? lhs[i] : 0
            let b = i < rhs.count ? rhs[i] : 0
            if a != b { return a > b }
        }
        return false
    }
}
