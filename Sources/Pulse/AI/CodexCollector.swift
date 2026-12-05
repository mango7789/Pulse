import Foundation

/// Incrementally collects GPT/Codex request metrics and live running state from ~/.codex
/// using zero-dictionary typed Decodable envelopes and string interning.
final class CodexCollector: @unchecked Sendable {
    private final class Rollout {
        var foundSessionMeta = false
        var sessionId: String
        var currentModel = "gpt"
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

    private static let responseItemMarker = Data("\"response_item\"".utf8)
    private static let timestampMarker = Data("\"timestamp\":".utf8)

    private let decoder = JSONDecoder()
    private let codexRoot: String
    private let tails = JSONLTails<Rollout>()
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

    private func intern(_ s: String) -> String {
        if let existing = internedStrings[s] { return existing }
        if internedStrings.count >= 256 { internedStrings.removeAll(keepingCapacity: true) }
        internedStrings[s] = s
        return s
    }

    init(homeDirectory: String = NSHomeDirectory()) {
        self.codexRoot = (homeDirectory as NSString).appendingPathComponent(".codex")
    }

    func collect() -> CollectorSnapshot {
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
        var batches = [RecordBatch]()
        var runningSessions: [ActiveSession] = []
        let now = Date()

        for path in rolloutPaths {
            let fresh = health.read(path) {
                try tails.read(path, initial: { Rollout(path, $0) }) { state, data, modified in
                    self.consume(data, into: state, modified: modified, threadModels: threadModels)
                }
            }
            guard let parsed = fresh ?? tails.cached(path) else { continue }
            if let batch = parsed.history.batch() { batches.append(batch) }

            if parsed.isRunning && now.timeIntervalSince(parsed.updatedAt) < 600 {
                runningSessions.append(ActiveSession(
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
                ))
            }
        }

        tails.prune(Set(rolloutPaths))
        return CollectorSnapshot(
            batches: batches,
            sessions: runningSessions,
            health: [health.finish(hasData: !batches.isEmpty)] + [databaseHealth].compactMap { $0 }
        )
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

    private static func extractHeaderTimestamp(from line: Data) -> Date? {
        let head = line.prefix(200)
        guard let keyRange = head.range(of: timestampMarker) else { return nil }
        var idx = keyRange.upperBound
        let end = head.endIndex
        while idx < end && (head[idx] == 0x20 || head[idx] == 0x09) { idx += 1 }
        guard idx < end && head[idx] == 0x22 else { return nil }
        idx += 1
        let start = idx
        while idx < end && head[idx] != 0x22 { idx += 1 }
        guard idx > start, let iso = String(data: head[start..<idx], encoding: .utf8) else { return nil }
        return AIFormatters.parseISO8601(iso)
    }

    private func consume(_ data: Data, into r: Rollout, modified: Date, threadModels: [String: String]) {
        r.line += 1
        let head = data.prefix(160)
        if head.range(of: Self.responseItemMarker) != nil {
            r.updatedAt = Self.extractHeaderTimestamp(from: data) ?? modified
            return
        }

        guard let header = try? decoder.decode(LineHeader.self, from: data) else { return }
        let ts = header.timestamp.flatMap(AIFormatters.parseISO8601) ?? modified
        r.updatedAt = ts

        switch header.type {
        case "session_meta":
            guard !r.foundSessionMeta, let meta = try? decoder.decode(SessionMetaLine.self, from: data) else { return }
            r.foundSessionMeta = true
            if let id = meta.payload.id { r.sessionId = id }
            let rawProj = Project.resolve(meta.payload.cwd)
            r.project = rawProj.projectPath != nil
                ? Project(cwd: rawProj.cwd.map(intern), projectPath: rawProj.projectPath.map(intern), customName: rawProj.customName.map(intern))
                : .unknown
            if let model = threadModels[r.sessionId], !model.isEmpty { r.currentModel = intern(model) }

        case "turn_context":
            guard let ctx = try? decoder.decode(TurnContextLine.self, from: data) else { return }
            if let m = ctx.payload.model, !m.isEmpty { r.currentModel = intern(m) }

        case "token_usage_record":
            guard let rec = try? decoder.decode(TokenUsageLine.self, from: data),
                  let u = rec.payload.usage else { return }
            let input = u.input_tokens ?? 0
            let output = u.output_tokens ?? 0
            guard input > 0 || output > 0 else { return }
            let turn = rec.payload.turn_id ?? "line-\(r.line)"
            let rawModel = rec.payload.model.flatMap { $0.isEmpty ? nil : $0 } ?? r.currentModel
            let model = intern(rawModel)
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
            case "task_complete":
                r.isRunning = false
                if let turn = ev.payload.turn_id,
                   let ms = ev.payload.duration_ms, ms > 0 {
                    let ttft = ev.payload.time_to_first_token_ms ?? 0
                    let genSec = (ms > ttft + 80 ? ms - ttft : ms) / 1000.0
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
