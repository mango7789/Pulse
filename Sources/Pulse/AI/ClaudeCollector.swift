import Foundation

/// Incrementally collects Claude Code request metrics and live running state from ~/.claude/projects/*/*.jsonl
/// using header gating for snapshot/progress noise, cached cwd project resolution, and persistent cold-file caching.
final class ClaudeCollector: @unchecked Sendable {
    private final class Session {
        let sessionId: String
        var currentModel = "claude"
        var lastRawCwd = ""
        var project: Project
        var isRunning = false
        var updatedAt: Date
        var previousTimestamp: Date?
        var history = RequestHistory()
        var messageIndices = [String: Int]()
        var latestTPS: Double?
        var totalTokens = 0
        var line = 0

        init(_ path: String, _ date: Date, project: Project) {
            let url = URL(fileURLWithPath: path)
            let parent = url.deletingLastPathComponent().lastPathComponent
            let stem = url.deletingPathExtension().lastPathComponent
            self.sessionId = "Claude Code::\(parent)::\(stem)"
            self.updatedAt = date
            self.project = project
        }
    }

    private struct LineEnvelope: Decodable {
        struct Usage: Decodable {
            let input_tokens: Int?
            let cache_creation_input_tokens: Int?
            let cache_read_input_tokens: Int?
            let output_tokens: Int?
        }
        struct Message: Decodable {
            let id: String?
            let model: String?
            let stop_reason: String?
            let usage: Usage?
        }
        let type: String?
        let subtype: String?
        let uuid: String?
        let cwd: String?
        let timestamp: String?
        let isSidechain: Bool?
        let isMeta: Bool?
        let message: Message?
    }

    private static let ignorableMarkers: [Data] = [
        Data("\"type\":\"file-history-snapshot\"".utf8),
        Data("\"type\": \"file-history-snapshot\"".utf8),
        Data("\"type\":\"progress\"".utf8),
        Data("\"type\": \"progress\"".utf8),
        Data("\"type\":\"summary\"".utf8),
        Data("\"type\": \"summary\"".utf8),
        Data("\"type\":\"queue-operation\"".utf8),
        Data("\"type\": \"queue-operation\"".utf8)
    ]

    private let decoder = JSONDecoder()
    private let projectsRoot: String
    private let tails = JSONLTails<Session>()
    private let coldCache = LocalColdFileCache(name: "claude")
    private let health = HealthTracker("Claude Code 日志")
    private let rootListing = DirectoryListings<[String]>()
    private let subListings = DirectoryListings<[String]>()
    private var internedStrings = [String: String]()
    private var hasCompletedInitialScan = false
    private var fallbackByFilePath = [String: Project]()
    private var activeBatchesByPath = [String: RecordBatch]()
    private var activeSessionsByPath = [String: ActiveSession]()
    private var lastHealthSnapshot = [CollectorHealth]()

    var hasResidentColdMemory: Bool {
        coldCache.hasResidentRows
    }

    @discardableResult
    func evictIdleColdMemory() -> CollectorSnapshot {
        coldCache.evictRowsForIdle()
        internedStrings.removeAll(keepingCapacity: false)
        return assembleSnapshot()
    }

    func hydrateColdMemoryIfNeeded() -> CollectorSnapshot? {
        guard coldCache.hydrateRowsIfNeeded() else { return nil }
        return assembleSnapshot()
    }

    private func intern(_ s: String) -> String {
        if s.utf8.count <= 15 { return s }
        if let existing = internedStrings[s] { return existing }
        if internedStrings.count >= 512 { internedStrings.removeAll(keepingCapacity: true) }
        internedStrings[s] = s
        return s
    }

    init(homeDirectory: String = NSHomeDirectory()) {
        self.projectsRoot = ((homeDirectory as NSString)
            .appendingPathComponent(".claude") as NSString)
            .appendingPathComponent("projects")
    }

    func collect(changedPaths: Set<String>? = nil) -> CollectorSnapshot {
        let fm = FileManager.default
        guard fm.fileExists(atPath: projectsRoot) else {
            return CollectorSnapshot(batches: [], sessions: [], health: [])
        }

        coldCache.loadIfNeeded()
        if hasCompletedInitialScan,
           let targets = changedPaths,
           !targets.isEmpty,
           targets.allSatisfy({ fallbackByFilePath[$0] != nil }) {
            let now = Date()
            for filePath in targets {
                guard let fallback = fallbackByFilePath[filePath] else { continue }
                _ = processFile(filePath: filePath, fallbackProject: fallback, now: now)
            }
            return assembleSnapshot()
        }

        health.begin()
        var seenFiles = Set<String>()
        var activeTailFiles = Set<String>()
        fallbackByFilePath.removeAll(keepingCapacity: true)
        activeBatchesByPath.removeAll(keepingCapacity: true)
        activeSessionsByPath.removeAll(keepingCapacity: true)
        let now = Date()

        let projectDirs = health.read(projectsRoot, optional: true) {
            try rootListing.read(projectsRoot) {
                try fm.contentsOfDirectory(atPath: projectsRoot)
            }
        } ?? []

        for dirName in projectDirs where !dirName.hasPrefix(".") {
            let dirPath = (projectsRoot as NSString).appendingPathComponent(dirName)
            let files = health.read(dirPath, optional: true) {
                try subListings.read(dirPath) {
                    try fm.contentsOfDirectory(atPath: dirPath).filter { $0.hasSuffix(".jsonl") }
                }
            } ?? []

            let fallbackProject = Self.projectFromEncodedDir(dirName, intern: intern)

            for fileName in files {
                let filePath = (dirPath as NSString).appendingPathComponent(fileName)
                seenFiles.insert(filePath)
                fallbackByFilePath[filePath] = fallbackProject
                if processFile(filePath: filePath, fallbackProject: fallbackProject, now: now) {
                    activeTailFiles.insert(filePath)
                }
            }
        }

        rootListing.finish()
        subListings.finish()
        tails.prune(activeTailFiles)
        coldCache.pruneAndFlush(seen: seenFiles)
        hasCompletedInitialScan = true

        let hasData = coldCache.coalescedBatch() != nil || !activeBatchesByPath.isEmpty || !activeSessionsByPath.isEmpty
        let h = health.finish(hasData: hasData)
        lastHealthSnapshot = [h]
        return assembleSnapshot()
    }

    @discardableResult
    private func processFile(filePath: String, fallbackProject: Project, now: Date) -> Bool {
        guard let stamp = health.read(filePath, optional: true, { try FileStamp(filePath) }) else {
            activeBatchesByPath.removeValue(forKey: filePath)
            activeSessionsByPath.removeValue(forKey: filePath)
            return false
        }

        if coldCache.lookup(filePath, stamp: stamp) != nil {
            activeBatchesByPath.removeValue(forKey: filePath)
            activeSessionsByPath.removeValue(forKey: filePath)
            return false
        }

        coldCache.remove(filePath)
        guard let session = health.read(filePath, optional: true, {
            try tails.read(
                filePath,
                stamp: stamp,
                initial: { Session(filePath, $0, project: fallbackProject) },
                shouldConsumeFullLine: { header, s, _ in
                    s.line += 1
                    for marker in Self.ignorableMarkers where header.range(of: marker) != nil {
                        return false
                    }
                    return true
                },
                consume: { s, line, modified in
                    self.consume(line, session: s, modified: modified)
                }
            )
        }) else {
            activeBatchesByPath.removeValue(forKey: filePath)
            activeSessionsByPath.removeValue(forKey: filePath)
            return false
        }

        let isStillRunning = session.isRunning && now.timeIntervalSince(session.updatedAt) < 180
        if !isStillRunning
            && now.timeIntervalSince(stamp.modified) >= 600
            && tails.settledEntry(filePath) != nil {
            coldCache.storeEntry(
                filePath,
                stamp: stamp,
                latestModel: session.currentModel,
                totalTokens: session.totalTokens,
                latestTPS: session.latestTPS,
                lastStepAt: session.updatedAt,
                project: session.project,
                rows: session.history.rows
            )
            tails.remove(filePath)
            activeBatchesByPath.removeValue(forKey: filePath)
            activeSessionsByPath.removeValue(forKey: filePath)
            return false
        }

        if let batch = session.history.batch() {
            activeBatchesByPath[filePath] = batch
        } else {
            activeBatchesByPath.removeValue(forKey: filePath)
        }

        if isStillRunning {
            activeSessionsByPath[filePath] = ActiveSession(
                id: session.sessionId,
                provider: .claude,
                sourceApp: "Claude Code",
                title: "",
                model: session.currentModel,
                state: .running(detail: "运行中"),
                updatedAt: session.updatedAt,
                totalTokens: session.totalTokens,
                latestTPS: session.latestTPS,
                project: session.project
            )
        } else {
            activeSessionsByPath.removeValue(forKey: filePath)
        }
        return true
    }

    private func assembleSnapshot() -> CollectorSnapshot {
        var batches = [RecordBatch]()
        batches.reserveCapacity(1 + activeBatchesByPath.count)
        if let cold = coldCache.coalescedBatch() { batches.append(cold) }
        batches.append(contentsOf: activeBatchesByPath.values)
        return CollectorSnapshot(
            batches: batches,
            sessions: Array(activeSessionsByPath.values),
            health: lastHealthSnapshot
        )
    }

    private func consume(_ line: Data, session s: Session, modified: Date) {
        guard let env = try? decoder.decode(LineEnvelope.self, from: line) else { return }
        let kind = env.type ?? ""
        if let cwd = env.cwd, !cwd.isEmpty, cwd != s.lastRawCwd {
            s.lastRawCwd = cwd
            let resolved = Project.resolve(cwd)
            if resolved.projectPath != nil {
                s.project = Project(
                    projectPath: resolved.projectPath.map(intern),
                    customName: resolved.customName.map(intern)
                )
            }
        }

        let isMain = !(env.isSidechain ?? false)
        let ts = env.timestamp.flatMap(AIFormatters.parseISO8601)

        if isMain && kind == "system" && env.subtype == "turn_duration" {
            s.isRunning = false
            s.updatedAt = ts ?? modified
            return
        }

        guard kind == "user" || kind == "assistant" else { return }
        if kind == "user" && (env.isMeta ?? false) { return }

        let dt: Double?
        if let ts, let prev = s.previousTimestamp {
            let diff = ts.timeIntervalSince(prev)
            dt = (0.2...180).contains(diff) ? diff : nil
        } else {
            dt = nil
        }
        if let ts { s.previousTimestamp = ts }

        if isMain {
            s.updatedAt = ts ?? modified
            if kind == "assistant", let stop = env.message?.stop_reason,
               stop == "end_turn" || stop == "stop_sequence" {
                s.isRunning = false
            } else {
                s.isRunning = true
            }
        }

        guard kind == "assistant",
              let msg = env.message,
              let usage = msg.usage,
              let model = msg.model, !model.isEmpty else { return }

        let cached = max(0, usage.cache_read_input_tokens ?? 0)
        let input = max(0, usage.input_tokens ?? 0)
            + max(0, usage.cache_creation_input_tokens ?? 0)
            + cached
        let output = max(0, usage.output_tokens ?? 0)
        guard input > 0 || output > 0 else { return }

        let internedModel = intern(model)
        s.currentModel = internedModel

        let key = msg.id ?? env.uuid ?? "line-\(s.line)"
        if let existingIdx = s.messageIndices[key] {
            let old = s.history.rows[existingIdx]
            let newOut = max(output, old.outputTokens)
            let newIn = max(input, old.inputTokens)
            let newCached = max(cached, old.cachedTokens)
            let newTPS: Double? = old.tps ?? (dt.flatMap { d in
                let rate = Double(newOut) / d
                return (0.5...1500).contains(rate) ? rate : nil
            })
            let deltaTok = (newIn + newOut) - (old.inputTokens + old.outputTokens)
            if deltaTok > 0 { s.totalTokens += deltaTok }
            if let newTPS { s.latestTPS = newTPS }
            s.history.rows[existingIdx] = RequestRecord(
                provider: .claude,
                model: internedModel,
                timestamp: old.timestamp,
                inputTokens: newIn,
                cachedTokens: newCached,
                outputTokens: newOut,
                tps: newTPS,
                project: s.project
            )
        } else {
            let tps: Double? = dt.flatMap { d in
                guard output > 0 else { return nil }
                let rate = Double(output) / d
                return (0.5...1500).contains(rate) ? rate : nil
            }
            if let tps { s.latestTPS = tps }
            s.totalTokens += input + output
            s.messageIndices[key] = s.history.rows.count
            s.history.rows.append(RequestRecord(
                provider: .claude,
                model: internedModel,
                timestamp: ts ?? modified,
                inputTokens: input,
                cachedTokens: cached,
                outputTokens: output,
                tps: tps,
                project: s.project
            ))
        }
    }

    private static func projectFromEncodedDir(_ encoded: String, intern: (String) -> String) -> Project {
        guard encoded.hasPrefix("-") else { return .unknown }
        let candidate = "/" + encoded.dropFirst().replacingOccurrences(of: "-", with: "/")
        let resolved = Project.resolve(candidate)
        if resolved.projectPath != nil {
            return Project(
                projectPath: resolved.projectPath.map(intern),
                customName: resolved.customName.map(intern)
            )
        }
        return .unknown
    }
}
