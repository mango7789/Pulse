import Foundation

/// Incrementally collects Claude Code request metrics and live running state from ~/.claude/projects/*/*.jsonl
/// using lightweight typed Decodable envelopes and string interning.
final class ClaudeCollector: @unchecked Sendable {
    private final class Session {
        let sessionId: String
        var currentModel = "claude"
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

    private let decoder = JSONDecoder()
    private let projectsRoot: String
    private let tails = JSONLTails<Session>()
    private let health = HealthTracker("Claude Code 日志")
    private let rootListing = DirectoryListings<[String]>()
    private let subListings = DirectoryListings<[String]>()
    private var internedStrings = [String: String]()

    private func intern(_ s: String) -> String {
        if let existing = internedStrings[s] { return existing }
        if internedStrings.count >= 256 { internedStrings.removeAll(keepingCapacity: true) }
        internedStrings[s] = s
        return s
    }

    init(homeDirectory: String = NSHomeDirectory()) {
        self.projectsRoot = ((homeDirectory as NSString)
            .appendingPathComponent(".claude") as NSString)
            .appendingPathComponent("projects")
    }

    func collect() -> CollectorSnapshot {
        let fm = FileManager.default
        guard fm.fileExists(atPath: projectsRoot) else {
            return CollectorSnapshot(batches: [], sessions: [], health: [])
        }

        health.begin()
        var batches = [RecordBatch]()
        var runningSessions = [ActiveSession]()
        var seenFiles = Set<String>()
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
                guard let session = health.read(filePath, optional: true, {
                    try tails.read(filePath, initial: { Session(filePath, $0, project: fallbackProject) }) { s, line, modified in
                        self.consume(line, session: s, modified: modified)
                    }
                }) else { continue }

                if let batch = session.history.batch() {
                    batches.append(batch)
                }

                if session.isRunning && now.timeIntervalSince(session.updatedAt) < 900 {
                    runningSessions.append(ActiveSession(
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
                    ))
                }
            }
        }

        rootListing.finish()
        subListings.finish()
        tails.prune(seenFiles)

        let h = health.finish(hasData: !batches.isEmpty || !runningSessions.isEmpty)
        return CollectorSnapshot(batches: batches, sessions: runningSessions, health: [h])
    }

    private func consume(_ line: Data, session s: Session, modified: Date) {
        s.line += 1
        guard let env = try? decoder.decode(LineEnvelope.self, from: line) else { return }
        let kind = env.type ?? ""
        if let cwd = env.cwd, !cwd.isEmpty {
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
