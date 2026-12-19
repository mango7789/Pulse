import Foundation

/// Incrementally collects GPT/Codex request metrics and live running state from ~/.codex
/// using 384-byte header gating, active large-file checkpoints, coalesced cold-file caching,
/// and targeted single-file incremental updates during active streaming.
final class CodexCollector: @unchecked Sendable {
    private final class Rollout {
        var foundSessionMeta = false
        var sessionId: String
        var currentModel = "gpt"
        var lastRawCwd = ""
        var project = Project.unknown
        var isRunning = false
        var updatedAt: Date
        var history = RequestHistory()
        var turnTimings = [String: Double]()
        var turnIndices = [String: [Int]]()
        var latestTPS: Double?
        var totalTokens = 0
        var line = 0

        init(_ path: String, _ date: Date) {
            sessionId = URL(fileURLWithPath: path).lastPathComponent
            updatedAt = date
        }

        init(from cp: ActiveCodexCheckpoint) {
            self.foundSessionMeta = cp.foundSessionMeta
            self.sessionId = cp.sessionId
            self.currentModel = cp.currentModel
            self.lastRawCwd = cp.lastRawCwd
            self.project = cp.project
            self.isRunning = cp.isRunning
            self.updatedAt = Date(timeIntervalSince1970: cp.updatedAtEpoch)
            self.history = RequestHistory()
            self.history.rows = cp.rows
            self.turnTimings = cp.turnTimings
            self.turnIndices = cp.turnIndices
            self.latestTPS = cp.latestTPS
            self.totalTokens = cp.totalTokens
            self.line = cp.line
        }
    }

    private struct LineHeader: Decodable {
        let type: String
        let timestamp: String?
    }

    private struct SessionMetaLine: Decodable {
        struct Payload: Decodable {
            let id: String?
            let cwd: String?
        }
        let timestamp: String?
        let payload: Payload
    }

    private struct TurnContextLine: Decodable {
        struct Payload: Decodable {
            let model: String?
            let cwd: String?
        }
        let timestamp: String?
        let payload: Payload
    }

    private struct TokenUsageLine: Decodable {
        struct Usage: Decodable {
            let input_tokens: Int?
            let cached_input_tokens: Int?
            let output_tokens: Int?
        }
        struct Payload: Decodable {
            let turn_id: String?
            let model: String?
            let usage: Usage?
        }
        let timestamp: String?
        let payload: Payload
    }

    private struct EventMsgLine: Decodable {
        struct Payload: Decodable {
            let type: String?
            let turn_id: String?
            let duration_ms: Double?
            let time_to_first_token_ms: Double?
        }
        let timestamp: String?
        let payload: Payload
    }

    private static let tokenUsageMarker = Data("\"token_usage_record\"".utf8)
    private static let turnContextMarker = Data("\"turn_context\"".utf8)
    private static let sessionMetaMarker = Data("\"session_meta\"".utf8)
    private static let taskStartedMarker = Data("\"task_started\"".utf8)
    private static let taskCompleteMarker = Data("\"task_complete\"".utf8)
    private static let turnAbortedMarker = Data("\"turn_aborted\"".utf8)
    private static let timestampMarker = Data("\"timestamp\":".utf8)

    private let decoder = JSONDecoder()
    private let codexRoot: String
    private let tails = JSONLTails<Rollout>()
    private let coldCache = LocalColdFileCache(name: "codex")
    private let activeCheckpoints = ActiveCodexCheckpointCache()
    private let health = HealthTracker("Codex 日志")
    private struct Children {
        var folders = [URL]()
        var logs = [String]()
    }
    private let directories = DirectoryListings<Children>()
    private let database = HealthTracker("Codex 会话元数据")
    private let metadataCache = SQLiteQueryCache<[String: String]>()
    private var databaseHealth: CollectorHealth?
    private var internedStrings = [String: String]()

    // Cached incremental state for zero-directory-walk single-file streaming refreshes
    private var hasCompletedInitialScan = false
    private var knownRolloutSet = Set<String>()
    private var activeBatchesByPath = [String: RecordBatch]()
    private var activeSessionsByPath = [String: ActiveSession]()
    private var lastHealthSnapshot = [CollectorHealth]()

    private func intern(_ s: String) -> String {
        if s.utf8.count <= 15 { return s }
        if let existing = internedStrings[s] { return existing }
        if internedStrings.count >= 512 { internedStrings.removeAll(keepingCapacity: true) }
        internedStrings[s] = s
        return s
    }

    init(homeDirectory: String = NSHomeDirectory()) {
        self.codexRoot = (homeDirectory as NSString).appendingPathComponent(".codex")
    }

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

    func collect(changedPaths: Set<String>? = nil) -> CollectorSnapshot {
        coldCache.loadIfNeeded()
        activeCheckpoints.loadIfNeeded()

        if hasCompletedInitialScan,
           let targets = changedPaths,
           !targets.isEmpty,
           targets.allSatisfy({ knownRolloutSet.contains($0) }) {
            let threadModels = loadThreadModels()
            let now = Date()
            for path in targets {
                processSingleFile(path: path, now: now, threadModels: threadModels)
            }
            activeCheckpoints.pruneAndFlush(activePaths: Set(activeBatchesByPath.keys).union(activeSessionsByPath.keys))
            return assembleSnapshot()
        }

        let fm = FileManager.default
        let sessionsRoot = (codexRoot as NSString).appendingPathComponent("sessions")
        health.begin()
        let threadModels = loadThreadModels()
        let root = URL(fileURLWithPath: sessionsRoot)
        var rolloutPaths = [String]()
        var folders = [root]
        while let folder = folders.popLast() {
            let children = health.read(folder.path, optional: folder == root) {
                try directories.read(folder.path) {
                    var result = Children()
                    let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
                    for item in try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys)) {
                        let values = try item.resourceValues(forKeys: keys)
                        if values.isDirectory == true && values.isSymbolicLink != true {
                            result.folders.append(item)
                        } else if item.pathExtension == "jsonl" {
                            result.logs.append(item.path)
                        }
                    }
                    return result
                }
            }
            if let children {
                folders += children.folders
                rolloutPaths += children.logs
            }
        }
        directories.finish()

        let rolloutSet = Set(rolloutPaths)
        knownRolloutSet = rolloutSet
        activeBatchesByPath.removeAll(keepingCapacity: true)
        activeSessionsByPath.removeAll(keepingCapacity: true)
        var activeTailPaths = Set<String>()
        let now = Date()

        for path in rolloutPaths {
            if processSingleFile(path: path, now: now, threadModels: threadModels) {
                activeTailPaths.insert(path)
            }
        }

        tails.prune(activeTailPaths)
        coldCache.pruneAndFlush(seen: rolloutSet)
        activeCheckpoints.pruneAndFlush(activePaths: activeTailPaths)
        hasCompletedInitialScan = true

        let hasAnyData = coldCache.coalescedBatch() != nil || !activeBatchesByPath.isEmpty
        lastHealthSnapshot = [health.finish(hasData: hasAnyData)] + [databaseHealth].compactMap { $0 }
        return assembleSnapshot()
    }

    @discardableResult
    private func processSingleFile(path: String, now: Date, threadModels: [String: String]) -> Bool {
        guard let stamp = health.read(path, { try FileStamp(path) }) else {
            activeBatchesByPath.removeValue(forKey: path)
            activeSessionsByPath.removeValue(forKey: path)
            return false
        }
        if coldCache.lookup(path, stamp: stamp) != nil {
            activeBatchesByPath.removeValue(forKey: path)
            activeSessionsByPath.removeValue(forKey: path)
            return false
        }

        coldCache.remove(path)
        if !tails.hasEntry(path), let cp = activeCheckpoints.checkpoint(for: path),
           cp.cursor.inode == stamp.inode, cp.cursor.device == stamp.device, stamp.size >= cp.cursor.byteOffset {
            tails.seedCheckpoint(path, cursor: cp.cursor, state: Rollout(from: cp))
        }

        let fresh = health.read(path) {
            try tails.read(
                path,
                stamp: stamp,
                initial: { Rollout(path, $0) },
                shouldConsumeFullLine: { header, state, modified in
                    Self.shouldConsumeLine(header: header, into: state, modified: modified)
                },
                consume: { state, data, modified in
                    self.consume(data, into: state, modified: modified, threadModels: threadModels)
                }
            )
        }
        guard let parsed = fresh ?? tails.cached(path) else {
            activeBatchesByPath.removeValue(forKey: path)
            activeSessionsByPath.removeValue(forKey: path)
            return false
        }

        let fileIdleAge = now.timeIntervalSince(stamp.modified)
        let isStillRunning = parsed.isRunning && now.timeIntervalSince(parsed.updatedAt) < 600

        if !isStillRunning && fileIdleAge >= 600 {
            parsed.turnIndices.removeAll(keepingCapacity: false)
            parsed.turnTimings.removeAll(keepingCapacity: false)
            if tails.settledEntry(path) != nil {
                coldCache.storeEntry(
                    path,
                    stamp: stamp,
                    latestModel: parsed.currentModel,
                    totalTokens: parsed.totalTokens,
                    latestTPS: parsed.latestTPS,
                    lastStepAt: parsed.updatedAt,
                    project: parsed.project,
                    rows: parsed.history.rows
                )
                activeCheckpoints.remove(path)
                tails.remove(path)
                activeBatchesByPath.removeValue(forKey: path)
                activeSessionsByPath.removeValue(forKey: path)
                return false
            }
        }

        // Persist 1MB-granularity cursor checkpoint for large active files (e.g. 400MB+ multi-day sessions)
        if stamp.size >= 1_048_576 {
            activeCheckpoints.recordIfAdvanced(path: path) {
                guard let (cur, st) = tails.cursorSnapshot(path) else { return nil }
                return ActiveCodexCheckpoint(
                    cursor: cur,
                    foundSessionMeta: st.foundSessionMeta,
                    sessionId: st.sessionId,
                    currentModel: st.currentModel,
                    lastRawCwd: st.lastRawCwd,
                    project: st.project,
                    isRunning: st.isRunning,
                    updatedAtEpoch: st.updatedAt.timeIntervalSince1970,
                    latestTPS: st.latestTPS,
                    totalTokens: st.totalTokens,
                    line: st.line,
                    turnTimings: st.turnTimings,
                    turnIndices: st.turnIndices,
                    rows: st.history.rows
                )
            }
        }

        if let batch = parsed.history.batch() {
            activeBatchesByPath[path] = batch
        } else {
            activeBatchesByPath.removeValue(forKey: path)
        }

        if isStillRunning {
            activeSessionsByPath[path] = ActiveSession(
                id: "codex::" + parsed.sessionId,
                provider: .gpt,
                sourceApp: "Codex",
                title: "",
                model: parsed.currentModel,
                state: .running(detail: "运行中"),
                updatedAt: parsed.updatedAt,
                totalTokens: parsed.totalTokens,
                latestTPS: parsed.latestTPS,
                project: parsed.project
            )
        } else {
            activeSessionsByPath.removeValue(forKey: path)
        }
        return true
    }

    private func assembleSnapshot() -> CollectorSnapshot {
        var batches = [RecordBatch]()
        batches.reserveCapacity(1 + activeBatchesByPath.count)
        if let coldBatch = coldCache.coalescedBatch() {
            batches.append(coldBatch)
        }
        batches.append(contentsOf: activeBatchesByPath.values)
        let running = Array(activeSessionsByPath.values)
        return CollectorSnapshot(batches: batches, sessions: running, health: lastHealthSnapshot)
    }

    private func loadThreadModels() -> [String: String] {
        let dbPath = (codexRoot as NSString).appendingPathComponent("state_5.sqlite")
        let (models, status) = metadataCache.read(path: dbPath, tracker: database) { reader in
            var map: [String: String] = [:]
            reader.query("SELECT id, model FROM threads") { stmt in
                let id = SQLiteReader.string(stmt, col: 0)
                let model = SQLiteReader.string(stmt, col: 1)
                if !id.isEmpty && !model.isEmpty {
                    map[id] = intern(model)
                }
            }
            return map
        }
        databaseHealth = status
        return models
    }

    private static func extractHeaderTimestamp(from head: Data) -> Date? {
        let slice = head.prefix(220)
        guard let keyRange = slice.range(of: timestampMarker) else { return nil }
        var idx = keyRange.upperBound
        let end = slice.endIndex
        while idx < end && (slice[idx] == 0x20 || slice[idx] == 0x09) { idx += 1 }
        guard idx < end && slice[idx] == 0x22 else { return nil }
        idx += 1
        let start = idx
        while idx < end && slice[idx] != 0x22 { idx += 1 }
        guard idx > start else { return nil }
        return AIFormatters.parseISO8601Data(slice[start..<idx])
    }

    private static func shouldConsumeLine(header: Data, into r: Rollout, modified: Date) -> Bool {
        r.line += 1
        if header.range(of: tokenUsageMarker) != nil
            || header.range(of: turnContextMarker) != nil
            || (!r.foundSessionMeta && header.range(of: sessionMetaMarker) != nil)
            || header.range(of: taskStartedMarker) != nil
            || header.range(of: taskCompleteMarker) != nil
            || header.range(of: turnAbortedMarker) != nil {
            return true
        }
        r.updatedAt = extractHeaderTimestamp(from: header) ?? modified
        return false
    }

    private func updateProject(cwd: String?, into r: Rollout) {
        guard let cwd, !cwd.isEmpty, cwd != r.lastRawCwd else { return }
        r.lastRawCwd = cwd
        let rawProj = Project.resolve(cwd)
        if rawProj.projectPath != nil {
            r.project = Project(projectPath: rawProj.projectPath.map(intern), customName: rawProj.customName.map(intern))
        }
    }

    private func consume(_ data: Data, into r: Rollout, modified: Date, threadModels: [String: String]) {
        guard let header = try? decoder.decode(LineHeader.self, from: data) else { return }
        let ts = header.timestamp.flatMap(AIFormatters.parseISO8601) ?? modified
        r.updatedAt = ts

        switch header.type {
        case "session_meta":
            guard !r.foundSessionMeta, let meta = try? decoder.decode(SessionMetaLine.self, from: data) else { return }
            r.foundSessionMeta = true
            if let id = meta.payload.id { r.sessionId = id }
            updateProject(cwd: meta.payload.cwd, into: r)
            if let model = threadModels[r.sessionId], !model.isEmpty { r.currentModel = intern(model) }

        case "turn_context":
            guard let ctx = try? decoder.decode(TurnContextLine.self, from: data) else { return }
            if let m = ctx.payload.model, !m.isEmpty { r.currentModel = intern(m) }
            updateProject(cwd: ctx.payload.cwd, into: r)

        case "token_usage_record":
            guard let rec = try? decoder.decode(TokenUsageLine.self, from: data),
                  let u = rec.payload.usage else { return }
            let input = u.input_tokens ?? 0
            let output = u.output_tokens ?? 0
            guard input > 0 || output > 0 else { return }
            let turn = rec.payload.turn_id ?? "line-\(r.line)"
            let rawModel = rec.payload.model.flatMap { $0.isEmpty ? nil : $0 } ?? r.currentModel
            let model = intern(rawModel)
            if r.turnIndices.count > 48 && r.turnIndices[turn] == nil {
                r.turnIndices.removeAll(keepingCapacity: true)
            }
            r.turnIndices[turn, default: []].append(r.history.rows.count)
            r.history.rows.append(RequestRecord(
                provider: .gpt,
                model: model,
                timestamp: ts,
                inputTokens: input,
                cachedTokens: u.cached_input_tokens ?? 0,
                outputTokens: output,
                tps: nil,
                project: r.project
            ))
            r.totalTokens += input + output
            applyTiming(turn, to: r)

        case "event_msg":
            guard let ev = try? decoder.decode(EventMsgLine.self, from: data) else { return }
            switch ev.payload.type ?? "" {
            case "task_started":
                r.isRunning = true
            case "turn_aborted":
                r.isRunning = false
                if let turn = ev.payload.turn_id {
                    r.turnIndices.removeValue(forKey: turn)
                    r.turnTimings.removeValue(forKey: turn)
                }
            case "task_complete":
                r.isRunning = false
                if let turn = ev.payload.turn_id,
                   let ms = ev.payload.duration_ms, ms > 0 {
                    let ttft = ev.payload.time_to_first_token_ms ?? 0
                    let genSec = (ms > ttft + 80 ? ms - ttft : ms) / 1000.0
                    if r.turnTimings.count > 48 {
                        r.turnTimings.removeAll(keepingCapacity: true)
                    }
                    r.turnTimings[turn] = genSec
                    applyTiming(turn, to: r)
                }
            default:
                break
            }

        default:
            break
        }
    }

    private func applyTiming(_ turn: String, to r: Rollout) {
        guard let genSec = r.turnTimings[turn], let indices = r.turnIndices[turn] else { return }
        let output = indices.reduce(0) { $0 + r.history.rows[$1].outputTokens }
        let rate = Double(output) / genSec
        let tps = genSec >= 0.05 && (0.1...2500).contains(rate) ? rate : nil
        for index in indices {
            r.history.rows[index].tps = tps
        }
        r.latestTPS = r.history.rows.reversed().lazy.compactMap(\.tps).first
        r.turnTimings.removeValue(forKey: turn)
        r.turnIndices.removeValue(forKey: turn)
    }
}
