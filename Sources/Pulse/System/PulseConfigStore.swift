import AppKit
import Darwin
import Foundation

/// Single-file, dotfiles-friendly JSON configuration for Pulse (`~/.config/pulse/config.json`).
/// Transient UI cursors (such as active tab or chart sort toggles) intentionally stay in UserDefaults
/// so everyday browsing never dirties a Git-tracked dotfiles repository.
struct PulseConfig: Codable, Equatable, Sendable {
    struct MenuBarSection: Codable, Equatable, Sendable {
        var showModel: Bool
        var metrics: [String]
        var showSparkline: Bool
        var dividerStyle: String
        var aiDisplayMode: String
        var aiCostRange: String

        init(
            showModel: Bool = true,
            metrics: [String] = ["cpu"],
            showSparkline: Bool = false,
            dividerStyle: String = "line",
            aiDisplayMode: String = "cost",
            aiCostRange: String = "7d"
        ) {
            self.showModel = showModel
            self.metrics = metrics
            self.showSparkline = showSparkline
            self.dividerStyle = dividerStyle
            self.aiDisplayMode = aiDisplayMode
            self.aiCostRange = aiCostRange
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.showModel = try c.decodeIfPresent(Bool.self, forKey: .showModel) ?? true
            let rawMetrics = try c.decodeIfPresent([String].self, forKey: .metrics) ?? ["cpu"]
            self.metrics = rawMetrics
            self.showSparkline = try c.decodeIfPresent(Bool.self, forKey: .showSparkline) ?? false
            self.dividerStyle = try c.decodeIfPresent(String.self, forKey: .dividerStyle) ?? "line"
            self.aiDisplayMode = try c.decodeIfPresent(String.self, forKey: .aiDisplayMode) ?? "cost"
            self.aiCostRange = try c.decodeIfPresent(String.self, forKey: .aiCostRange) ?? "7d"
        }
    }

    struct GeneralSection: Codable, Equatable, Sendable {
        var appearance: String
        var refreshInterval: Double
        var alertsEnabled: Bool
        var globalHotKey: String
        var autoCheckUpdates: Bool

        init(
            appearance: String = "system",
            refreshInterval: Double = 2.0,
            alertsEnabled: Bool = false,
            globalHotKey: String = "opt_shift_p",
            autoCheckUpdates: Bool = true
        ) {
            self.appearance = appearance
            self.refreshInterval = refreshInterval
            self.alertsEnabled = alertsEnabled
            self.globalHotKey = globalHotKey
            self.autoCheckUpdates = autoCheckUpdates
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.appearance = try c.decodeIfPresent(String.self, forKey: .appearance) ?? "system"
            self.refreshInterval = try c.decodeIfPresent(Double.self, forKey: .refreshInterval) ?? 2.0
            self.alertsEnabled = try c.decodeIfPresent(Bool.self, forKey: .alertsEnabled) ?? false
            self.globalHotKey = try c.decodeIfPresent(String.self, forKey: .globalHotKey) ?? "opt_shift_p"
            self.autoCheckUpdates = try c.decodeIfPresent(Bool.self, forKey: .autoCheckUpdates) ?? true
        }
    }

    struct AISection: Codable, Equatable, Sendable {
        var defaultTimeRange: String
        var defaultProvider: String
        var customProjectNames: [String: String]

        init(
            defaultTimeRange: String = "1d",
            defaultProvider: String = "all",
            customProjectNames: [String: String] = [:]
        ) {
            self.defaultTimeRange = defaultTimeRange
            self.defaultProvider = defaultProvider
            self.customProjectNames = customProjectNames
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.defaultTimeRange = try c.decodeIfPresent(String.self, forKey: .defaultTimeRange) ?? "1d"
            self.defaultProvider = try c.decodeIfPresent(String.self, forKey: .defaultProvider) ?? "all"
            self.customProjectNames = try c.decodeIfPresent([String: String].self, forKey: .customProjectNames) ?? [:]
        }
    }

    struct RemotesSection: Codable, Equatable, Sendable {
        var enabledHosts: [String]
        var customHosts: [String]

        init(enabledHosts: [String] = [], customHosts: [String] = []) {
            self.enabledHosts = enabledHosts
            self.customHosts = customHosts
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.enabledHosts = try c.decodeIfPresent([String].self, forKey: .enabledHosts) ?? []
            self.customHosts = try c.decodeIfPresent([String].self, forKey: .customHosts) ?? []
        }
    }

    var version: Int
    var menuBar: MenuBarSection
    var general: GeneralSection
    var ai: AISection
    var remotes: RemotesSection

    init(
        version: Int = 1,
        menuBar: MenuBarSection = MenuBarSection(),
        general: GeneralSection = GeneralSection(),
        ai: AISection = AISection(),
        remotes: RemotesSection = RemotesSection()
    ) {
        self.version = version
        self.menuBar = menuBar
        self.general = general
        self.ai = ai
        self.remotes = remotes
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        self.menuBar = try c.decodeIfPresent(MenuBarSection.self, forKey: .menuBar) ?? MenuBarSection()
        self.general = try c.decodeIfPresent(GeneralSection.self, forKey: .general) ?? GeneralSection()
        self.ai = try c.decodeIfPresent(AISection.self, forKey: .ai) ?? AISection()
        self.remotes = try c.decodeIfPresent(RemotesSection.self, forKey: .remotes) ?? RemotesSection()
    }
}

// MARK: - Human-Readable Config Slugs

extension PulseConfig {
    static func encodeTimeRange(_ filter: TimeRangeFilter) -> String {
        switch filter {
        case .today: return "1d"
        case .sevenDays: return "7d"
        case .thirtyDays: return "30d"
        case .all: return "all"
        }
    }

    static func decodeTimeRange(_ raw: String) -> TimeRangeFilter {
        switch raw.lowercased() {
        case "1d", "today", "近1天": return .today
        case "7d", "7天": return .sevenDays
        case "30d", "30天": return .thirtyDays
        case "all", "全部": return .all
        default: return .today
        }
    }

    static func encodeProvider(_ filter: ProviderFilter) -> String {
        switch filter {
        case .all: return "all"
        case .gpt: return "gpt"
        case .gemini: return "gemini"
        case .claude: return "claude"
        }
    }

    static func decodeProvider(_ raw: String) -> ProviderFilter {
        switch raw.lowercased() {
        case "gpt": return .gpt
        case "gemini": return .gemini
        case "claude": return .claude
        default: return .all
        }
    }
}

// MARK: - Store (Atomic Debounced Writes + Zero-Wakeup External Reload on Popover Open)

@MainActor
final class PulseConfigStore {
    static let shared = PulseConfigStore()

    let configURL: URL
    private(set) var config: PulseConfig
    /// Suspends all disk writes during headless `--capture-previews` runs so temporary preview flags
    /// (such as `--appearance dark`) never overwrite or touch `~/.config/pulse/config.json`.
    var isPersistenceSuspended: Bool = false
    private var lastKnownMTime: (sec: Int, nsec: Int)?
    private var pendingSaveWorkItem: DispatchWorkItem?

    private init() {
        self.configURL = Self.resolveConfigURL()
        if let loaded = Self.readFromDisk(url: configURL) {
            self.config = loaded.config
            self.lastKnownMTime = loaded.mtime
        } else {
            self.config = Self.migrateFromLegacyUserDefaults()
            writeAtomicallyNow()
        }
    }

    func update(_ mutate: (inout PulseConfig) -> Void) {
        var next = config
        mutate(&next)
        guard next != config else { return }
        config = next
        guard !isPersistenceSuspended else { return }
        scheduleSave()
    }

    func flushNow() {
        pendingSaveWorkItem?.cancel()
        pendingSaveWorkItem = nil
        guard !isPersistenceSuspended else { return }
        writeAtomicallyNow()
    }

    /// Lightweight `stat()` mtime check called when opening the popover.
    /// Zero timers, zero FSEvents, zero background wakeups.
    func reloadIfModifiedOnDisk() -> PulseConfig? {
        guard let diskMTime = Self.fileMTime(at: configURL) else { return nil }
        if let known = lastKnownMTime, known.sec == diskMTime.sec && known.nsec == diskMTime.nsec {
            return nil
        }
        guard let loaded = Self.readFromDisk(url: configURL) else { return nil }
        lastKnownMTime = loaded.mtime
        guard loaded.config != config else { return nil }
        config = loaded.config
        return loaded.config
    }

    func openConfigFile() {
        if !FileManager.default.fileExists(atPath: configURL.path) {
            writeAtomicallyNow()
        }
        NSWorkspace.shared.open(configURL)
    }

    // MARK: - Private

    private func scheduleSave() {
        pendingSaveWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.pendingSaveWorkItem = nil
                self?.writeAtomicallyNow()
            }
        }
        pendingSaveWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.30, execute: work)
    }

    private func writeAtomicallyNow() {
        let fm = FileManager.default
        let dir = configURL.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard var data = try? encoder.encode(config) else { return }
        data.append(0x0A) // trailing newline for POSIX / Git friendliness

        do {
            try data.write(to: configURL, options: .atomic)
            lastKnownMTime = Self.fileMTime(at: configURL)
        } catch {
            // Keep in-memory state intact if disk is read-only
        }
    }

    private static func resolveConfigURL() -> URL {
        let env = ProcessInfo.processInfo.environment
        if let explicit = env["PULSE_CONFIG_PATH"], !explicit.isEmpty {
            let expanded = (explicit as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded)
        }
        if let xdg = env["XDG_CONFIG_HOME"], !xdg.isEmpty {
            let expanded = (xdg as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded)
                .appendingPathComponent("pulse", isDirectory: true)
                .appendingPathComponent("config.json")
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("pulse", isDirectory: true)
            .appendingPathComponent("config.json")
    }

    private static func fileMTime(at url: URL) -> (sec: Int, nsec: Int)? {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return nil }
        return (st.st_mtimespec.tv_sec, st.st_mtimespec.tv_nsec)
    }

    private static func readFromDisk(url: URL) -> (config: PulseConfig, mtime: (sec: Int, nsec: Int)?)? {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(PulseConfig.self, from: data) else {
            return nil
        }
        return (decoded, fileMTime(at: url))
    }

    private static func migrateFromLegacyUserDefaults() -> PulseConfig {
        let ud = UserDefaults.standard
        var cfg = PulseConfig()

        // Menu Bar
        if let savedMetrics = ud.stringArray(forKey: "Pulse.menuBarMetrics"), !savedMetrics.isEmpty {
            let valid = savedMetrics.filter { MenuBarMetric(rawValue: $0) != nil }
            cfg.menuBar.metrics = valid.isEmpty ? ["cpu"] : valid
        } else if let legacy = ud.string(forKey: "Pulse.menuBarMode") {
            switch legacy {
            case "cpu_mem": cfg.menuBar.metrics = ["cpu", "mem"]
            case "cpu_net": cfg.menuBar.metrics = ["cpu", "net"]
            case "cpu_pwr": cfg.menuBar.metrics = ["cpu", "pwr"]
            default: cfg.menuBar.metrics = ["cpu"]
            }
        }
        cfg.menuBar.showModel = ud.object(forKey: "Pulse.showMenuBarECG") as? Bool ?? true
        cfg.menuBar.showSparkline = ud.bool(forKey: "Pulse.showMenuBarSparkline")
        if let rawDisplay = ud.string(forKey: "menuBarDisplayMode"),
           let mode = MenuBarDisplayMode(rawValue: rawDisplay),
           mode == .cost || mode == .tokens {
            cfg.menuBar.aiDisplayMode = mode.rawValue
        }
        if let rawCostRange = ud.string(forKey: "menuBarCostRange"),
           MenuBarCostRange(rawValue: rawCostRange) != nil {
            cfg.menuBar.aiCostRange = rawCostRange
        }

        // General
        if let rawApp = ud.string(forKey: "Pulse.appearanceMode"),
           AppearanceMode(rawValue: rawApp) != nil {
            cfg.general.appearance = rawApp
        }
        let savedInterval = ud.double(forKey: "Pulse.refreshInterval")
        if RefreshIntervalOption(rawValue: savedInterval) != nil {
            cfg.general.refreshInterval = savedInterval
        }
        cfg.general.alertsEnabled = ud.bool(forKey: "Pulse.alertsEnabled")
        if let rawHK = ud.string(forKey: "Pulse.globalHotKey"),
           GlobalHotKeyPreset(rawValue: rawHK) != nil {
            cfg.general.globalHotKey = rawHK
        }

        // AI
        if let rawRange = ud.string(forKey: "Pulse.aiTimeRange") {
            cfg.ai.defaultTimeRange = PulseConfig.encodeTimeRange(PulseConfig.decodeTimeRange(rawRange))
        }
        if let rawProvider = ud.string(forKey: "Pulse.aiProviderFilter") {
            cfg.ai.defaultProvider = PulseConfig.encodeProvider(PulseConfig.decodeProvider(rawProvider))
        }
        if let names = ud.dictionary(forKey: "customProjectNames") as? [String: String] {
            cfg.ai.customProjectNames = names
        }

        // Remotes
        if let enabled = ud.stringArray(forKey: "remoteHosts") {
            cfg.remotes.enabledHosts = enabled
        }
        if let custom = ud.stringArray(forKey: "customRemoteHosts") {
            cfg.remotes.customHosts = custom
        }

        return cfg
    }
}
