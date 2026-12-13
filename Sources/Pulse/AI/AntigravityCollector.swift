import Foundation

/// Incrementally collects Gemini/Antigravity request metrics and live running state
/// with zero-dictionary streaming JSON decoding and string interning for minimal heap footprint.
final class AntigravityCollector: @unchecked Sendable {
    private struct DataSource {
        let rootPath: String
        let sourceName: String
        let idPrefix: String
        let extraConfigProjectsDir: String?
    }

    private struct ConversationRow {
        let id: String
        let status: String
        let lastModified: Date
        let project: Project
    }

    private struct ConversationSummarySnapshot {
        let rows: [ConversationRow]
        let parentByChild: [String: String]
    }

    private struct ConfigProjectMeta {
        let name: String
        let folderUri: String?
    }

    private struct PlannerLineEnvelope: Decodable {
        let type: String?
        let created_at: String?
        let model: String?
        let input_tokens: Int?
        let cache_read_tokens: Int?
        let output_tokens: Int?
    }

    private final class Transcript {
        var history = RequestHistory()
        var latestModel = "gemini"
        var totalTokens = 0
        var latestTPS: Double?
        var pendingRecord: Int?
        var lastStepAt: Date
        init(_ date: Date) { lastStepAt = date }
    }

    private static let plannerMarker = Data("\"PLANNER_RESPONSE\"".utf8)
    private static let createdAtMarker = Data("\"created_at\":".utf8)
    private static let unassignedProject = Project(
        cwd: nil,
        projectPath: "antigravity-project://outside-of-project",
        customName: "独立对话"
    )

    private let decoder = JSONDecoder()
    private let staticSources: [DataSource]
    private let configProjectsDir: String
    private let t3AntigravityProvidersDir: String
    private let tails = JSONLTails<Transcript>()
    private var trackers = [String: HealthTracker]()
    private var databases = [String: SQLiteQueryCache<ConversationSummarySnapshot>]()
    private let brainListings = DirectoryListings<[String]>()
    private let t3ProviderListings = DirectoryListings<[String]>()
    private let configProjectListings = DirectoryListings<[String: ConfigProjectMeta]>()
    private var projects = [String: Project]()
    private var internedStrings = [String: String]()

    private func intern(_ s: String) -> String {
        if let existing = internedStrings[s] { return existing }
        if internedStrings.count >= 256 { internedStrings.removeAll(keepingCapacity: true) }
        internedStrings[s] = s
        return s
    }

    private func tracker(_ name: String) -> HealthTracker {
        if let existing = trackers[name] { return existing }
        let tracker = HealthTracker(name)
        trackers[name] = tracker
        return tracker
    }

    init(homeDirectory: String = NSHomeDirectory()) {
        let geminiDir = (homeDirectory as NSString).appendingPathComponent(".gemini")
        self.configProjectsDir = (geminiDir as NSString).appendingPathComponent("config/projects")
        self.t3AntigravityProvidersDir = (homeDirectory as NSString).appendingPathComponent(".t3/userdata/providers/antigravity")
        self.staticSources = [
            DataSource(rootPath: (geminiDir as NSString).appendingPathComponent("antigravity"), sourceName: "Antigravity", idPrefix: "Antigravity", extraConfigProjectsDir: nil),
            DataSource(rootPath: (geminiDir as NSString).appendingPathComponent("antigravity-ide"), sourceName: "Antigravity IDE", idPrefix: "Antigravity IDE", extraConfigProjectsDir: nil),
            DataSource(rootPath: (geminiDir as NSString).appendingPathComponent("antigravity-cli"), sourceName: "Antigravity CLI", idPrefix: "Antigravity CLI", extraConfigProjectsDir: nil)
        ]
    }

    private func discoverSources() -> [DataSource] {
        var result = staticSources
        let fm = FileManager.default
        if let items = try? t3ProviderListings.read(t3AntigravityProvidersDir, load: {
            try fm.contentsOfDirectory(atPath: t3AntigravityProvidersDir).sorted()
        }) {
            for item in items where !item.hasPrefix(".") {
                let providerDir = (t3AntigravityProvidersDir as NSString).appendingPathComponent(item)
                let acpDir = (providerDir as NSString).appendingPathComponent("antigravity-acp")
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: acpDir, isDirectory: &isDir), isDir.boolValue {
                    result.append(DataSource(
                        rootPath: acpDir,
                        sourceName: "T3 Code",
                        idPrefix: "T3 Code::\(item)",
                        extraConfigProjectsDir: (providerDir as NSString).appendingPathComponent("config/projects")
                    ))
                }
            }
        }
        return result
    }

    func collect() -> CollectorSnapshot {
        let fm = FileManager.default
        var batches = [RecordBatch]()
        var runningSessions: [ActiveSession] = []
        var seenFiles = Set<String>()
        let sources = discoverSources()
        let baseConfigProjects = loadConfigProjects(from: configProjectsDir)

        var health = [CollectorHealth]()
        for source in sources {
            let log = tracker(source.sourceName + " 日志")
            log.begin()
            let beforeBatches = batches.count
            defer { health.append(log.finish(hasData: batches.count > beforeBatches)) }

            var configProjects = baseConfigProjects
            if let extraDir = source.extraConfigProjectsDir {
                for (k, v) in loadConfigProjects(from: extraDir) {
                    configProjects[k] = v
                }
            }
            let summarySnap = loadConversationSummaries(source: source, configProjects: configProjects, health: &health)
            let rows = summarySnap.rows
            let parentByChild = summarySnap.parentByChild
            let brainDir = (source.rootPath as NSString).appendingPathComponent("brain")

            var rowById: [String: ConversationRow] = [:]
            rowById.reserveCapacity(rows.count)
            for r in rows { rowById[r.id] = r }

            func rootRow(for id: String) -> ConversationRow? {
                if let direct = rowById[id] { return direct }
                var cur = id
                var depth = 0
                while let parent = parentByChild[cur], depth < 8 {
                    if let found = rowById[parent] { return found }
                    cur = parent
                    depth += 1
                }
                return nil
            }

            var cidSet = Set(rows.map(\.id))
            if let brainItems = log.read(brainDir, optional: true, { try brainListings.read(brainDir) { try fm.contentsOfDirectory(atPath: brainDir) } }) {
                for item in brainItems where !item.hasPrefix(".") {
                    cidSet.insert(item)
                }
            }

            let now = Date()
            for cid in cidSet {
                let transcriptPath = (brainDir as NSString)
                    .appendingPathComponent(cid)
                    .appending("/.system_generated/logs/transcript.jsonl")

                let isSubagent = parentByChild[cid] != nil
                let directRow = rowById[cid]
                let inheritedRow = isSubagent ? rootRow(for: cid) : directRow
                let project = inheritedRow?.project ?? Self.unassignedProject

                seenFiles.insert(transcriptPath)
                let parsed = log.read(transcriptPath, optional: true) {
                    try tails.read(transcriptPath, initial: Transcript.init) { t, line, modified in
                        self.consume(line, transcript: t, modified: modified, project: project)
                    }
                }

                if let parsed {
                    if parsed.history.rows.first.map({ $0.project != project }) == true {
                        for index in parsed.history.rows.indices {
                            parsed.history.rows[index].project = project
                        }
                    }
                    if let batch = parsed.history.batch() { batches.append(batch) }
                }

                if isSubagent { continue }
                let updatedAt = max(directRow?.lastModified ?? .distantPast, parsed?.lastStepAt ?? .distantPast)
                if updatedAt == .distantPast { continue }

                let status = directRow?.status ?? ""
                let age = now.timeIntervalSince(updatedAt)
                let isRunning = (status == "CASCADE_RUN_STATUS_RUNNING" && age < 1800)
                    || (directRow == nil && parsed != nil && age < 45)

                if isRunning {
                    let latestModel = parsed?.latestModel ?? "gemini"
                    runningSessions.append(ActiveSession(
                        id: "\(source.idPrefix)::\(cid)",
                        provider: Self.inferProvider(for: latestModel),
                        sourceApp: source.sourceName,
                        title: "",
                        model: latestModel,
                        state: .running(detail: "运行中"),
                        updatedAt: updatedAt,
                        totalTokens: parsed?.totalTokens ?? 0,
                        latestTPS: parsed?.latestTPS,
                        project: project
                    ))
                }
            }
        }

        brainListings.finish()
        t3ProviderListings.finish()
        configProjectListings.finish()
        tails.prune(seenFiles)
        return CollectorSnapshot(batches: batches, sessions: runningSessions, health: health)
    }

    private func loadConfigProjects(from dir: String) -> [String: ConfigProjectMeta] {
        let fm = FileManager.default
        guard let map = try? configProjectListings.read(dir, load: {
            var result: [String: ConfigProjectMeta] = [:]
            let items = try fm.contentsOfDirectory(atPath: dir)
            for file in items where file.hasSuffix(".json") {
                let fullPath = (dir as NSString).appendingPathComponent(file)
                guard let data = try? Data(contentsOf: URL(fileURLWithPath: fullPath)),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let id = (obj["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !id.isEmpty,
                      let name = (obj["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !name.isEmpty else { continue }
                var folderUri: String? = nil
                if let res = obj["projectResources"] as? [String: Any],
                   let arr = res["resources"] as? [[String: Any]],
                   let firstUri = arr.first?["folderUri"] as? String,
                   !firstUri.isEmpty {
                    folderUri = firstUri
                }
                result[id] = ConfigProjectMeta(name: intern(name), folderUri: folderUri)
            }
            return result
        }) else {
            return [:]
        }
        return map
    }

    private func loadConversationSummaries(
        source: DataSource,
        configProjects: [String: ConfigProjectMeta],
        health: inout [CollectorHealth]
    ) -> ConversationSummarySnapshot {
        let dbPath = (source.rootPath as NSString).appendingPathComponent("conversation_summaries.db")
        let cache = databases[dbPath] ?? SQLiteQueryCache<ConversationSummarySnapshot>()
        databases[dbPath] = cache
        let (snap, status) = cache.read(path: dbPath, tracker: tracker(source.sourceName + " 会话数据库")) { reader in
            var rawRows: [(id: String, status: String, lastModified: Date, workspaceRaw: String, projectId: String)] = []
            var hasWorkspace = false
            var hasProjectId = false
            var hasInlineParent = false
            var hasParentsTable = false
            reader.query("SELECT name FROM sqlite_master WHERE type='table' AND name='conversation_parents'") { _ in
                hasParentsTable = true
            }
            var parentByChild: [String: String] = [:]
            if hasParentsTable {
                var parentCols = Set<String>()
                reader.query("PRAGMA table_info(conversation_parents)") { stmt in
                    parentCols.insert(SQLiteReader.string(stmt, col: 1))
                }
                let childCol = parentCols.contains("conversation_id") ? "conversation_id" : (parentCols.contains("child_conversation_id") ? "child_conversation_id" : "")
                let parentCol = parentCols.contains("parent_id") ? "parent_id" : (parentCols.contains("parent_conversation_id") ? "parent_conversation_id" : "")
                if !childCol.isEmpty && !parentCol.isEmpty {
                    reader.query("SELECT \(childCol), \(parentCol) FROM conversation_parents") { stmt in
                        let child = SQLiteReader.string(stmt, col: 0)
                        let parent = SQLiteReader.string(stmt, col: 1)
                        if !child.isEmpty && !parent.isEmpty {
                            parentByChild[child] = parent
                        }
                    }
                }
            }
            reader.query("PRAGMA table_info(conversation_summaries)") { stmt in
                let colName = SQLiteReader.string(stmt, col: 1)
                if colName == "workspace_uris" { hasWorkspace = true }
                if colName == "project_id" { hasProjectId = true }
                if colName == "parent_conversation_id" { hasInlineParent = true }
            }
            let workspaceColumn = hasWorkspace ? "workspace_uris" : "''"
            let projectIdColumn = hasProjectId ? "project_id" : "''"
            let parentColumn = hasInlineParent ? "parent_conversation_id" : "''"
            let sql = "SELECT conversation_id, status, last_modified_time, \(workspaceColumn), \(projectIdColumn), \(parentColumn) FROM conversation_summaries"
            reader.query(sql) { stmt in
                let id = SQLiteReader.string(stmt, col: 0)
                let status = SQLiteReader.string(stmt, col: 1)
                let modStr = SQLiteReader.string(stmt, col: 2)
                let wsRaw = SQLiteReader.string(stmt, col: 3)
                let pid = SQLiteReader.string(stmt, col: 4)
                let inlineParent = SQLiteReader.string(stmt, col: 5)
                if !id.isEmpty && !inlineParent.isEmpty && parentByChild[id] == nil {
                    parentByChild[id] = inlineParent
                }
                if !id.isEmpty, let date = AIFormatters.parseISO8601(modStr), date.timeIntervalSince1970 > 1_000_000_000 {
                    rawRows.append((id, status, date, wsRaw, pid))
                }
            }

            var folderByProjectId: [String: Project] = [:]
            for r in rawRows where !r.projectId.isEmpty && r.projectId != "outside-of-project" && r.projectId != "default-cli-project" {
                if folderByProjectId[r.projectId] == nil {
                    let ws = workspace(r.workspaceRaw)
                    if ws.projectPath != nil {
                        folderByProjectId[r.projectId] = ws
                    }
                }
            }

            var resolvedByProjectKey: [String: Project] = [:]
            let mapped = rawRows.map { r in
                let ws = workspace(r.workspaceRaw)
                let resolvedProject: Project
                if r.projectId == "outside-of-project" || r.projectId.isEmpty || r.projectId == "default-cli-project" {
                    resolvedProject = ws.projectPath != nil ? ws : Self.unassignedProject
                } else if ws.projectPath == nil, let cachedProj = resolvedByProjectKey[r.projectId] {
                    resolvedProject = cachedProj
                } else {
                    let cfg = configProjects[r.projectId]
                    let cfgFolder = cfg?.folderUri.map(Project.resolve)
                    let bound = (ws.projectPath != nil ? ws : nil) ?? cfgFolder ?? folderByProjectId[r.projectId]
                    let cleanLabel = intern(cfg?.name ?? bound?.projectName ?? "独立对话")
                    let unifiedPath = intern(bound?.projectPath ?? "antigravity-project://\(r.projectId)")
                    let proj = Project(projectPath: unifiedPath, customName: cleanLabel)
                    if ws.projectPath == nil { resolvedByProjectKey[r.projectId] = proj }
                    resolvedProject = proj
                }
                return ConversationRow(
                    id: r.id,
                    status: r.status,
                    lastModified: r.lastModified,
                    project: resolvedProject
                )
            }
            return ConversationSummarySnapshot(rows: mapped, parentByChild: parentByChild)
        }
        health.append(status)
        return snap
    }

    private func workspace(_ raw: String) -> Project {
        if raw.isEmpty { return .unknown }
        if let p = projects[raw] { return p }
        let uris = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String] ?? [raw]
        let rawProj = uris.lazy.map(Project.resolve).first { $0.projectPath != nil } ?? .unknown
        let p = rawProj.projectPath != nil
            ? Project(projectPath: rawProj.projectPath.map(intern), customName: rawProj.customName.map(intern))
            : .unknown
        if projects.count >= 512 { projects.removeAll(keepingCapacity: true) }
        projects[raw] = p
        return p
    }

    /// Fast header-slice timestamp extraction (never touches multi-KB tool output bodies).
    private static func extractHeaderTimestamp(from line: Data) -> Date? {
        let head = line.prefix(320)
        guard let keyRange = head.range(of: createdAtMarker) else { return nil }
        var idx = keyRange.upperBound
        let end = head.endIndex
        while idx < end && (head[idx] == 0x20 || head[idx] == 0x09) { idx += 1 }
        guard idx < end && head[idx] == 0x22 else { return nil } // opening '"'
        idx += 1
        let start = idx
        while idx < end && head[idx] != 0x22 { idx += 1 }
        guard idx > start, let iso = String(data: head[start..<idx], encoding: .utf8) else { return nil }
        return AIFormatters.parseISO8601(iso)
    }

    private func consume(_ line: Data, transcript t: Transcript, modified: Date, project: Project) {
        let head = line.prefix(280)
        let isPlannerCandidate = head.range(of: Self.plannerMarker) != nil

        // Fast path: 90%+ of lines are GENERIC/USER_INPUT; skip huge JSON bodies with 0 allocations!
        if !isPlannerCandidate {
            if let index = t.pendingRecord {
                if let date = Self.extractHeaderTimestamp(from: line) {
                    let dt = date.timeIntervalSince(t.history.rows[index].timestamp)
                    let output = t.history.rows[index].outputTokens
                    if (0.2...180).contains(dt), output > 0 {
                        let rate = Double(output) / dt
                        if (0.5...1500).contains(rate) {
                            t.history.rows[index].tps = rate
                            t.latestTPS = rate
                        }
                    }
                    t.lastStepAt = date
                } else {
                    t.lastStepAt = modified
                }
                t.pendingRecord = nil
            } else {
                t.lastStepAt = Self.extractHeaderTimestamp(from: line) ?? modified
            }
            return
        }

        guard let env = try? decoder.decode(PlannerLineEnvelope.self, from: line) else { return }
        let date = env.created_at.flatMap(AIFormatters.parseISO8601)
        if let index = t.pendingRecord, let date {
            let dt = date.timeIntervalSince(t.history.rows[index].timestamp)
            let output = t.history.rows[index].outputTokens
            if (0.2...180).contains(dt), output > 0 {
                let rate = Double(output) / dt
                if (0.5...1500).contains(rate) {
                    t.history.rows[index].tps = rate
                    t.latestTPS = rate
                }
            }
        }
        t.pendingRecord = nil
        t.lastStepAt = date ?? modified

        guard env.type == "PLANNER_RESPONSE" else { return }
        let cached = env.cache_read_tokens ?? 0
        let input = (env.input_tokens ?? 0) + cached
        let output = env.output_tokens ?? 0
        guard input > 0 || output > 0 else { return }

        if let m = env.model, !m.isEmpty {
            t.latestModel = intern(m)
        }
        t.totalTokens += input + output
        if date != nil { t.pendingRecord = t.history.rows.count }
        t.history.rows.append(RequestRecord(
            provider: Self.inferProvider(for: t.latestModel),
            model: t.latestModel,
            timestamp: t.lastStepAt,
            inputTokens: input,
            cachedTokens: cached,
            outputTokens: output,
            tps: nil,
            project: project
        ))
    }

    private static func inferProvider(for model: String) -> AIProvider {
        let lower = model.lowercased()
        if lower.contains("claude") {
            return .claude
        }
        return .gemini
    }
}
