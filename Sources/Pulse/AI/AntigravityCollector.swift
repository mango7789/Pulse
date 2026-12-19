import Foundation

/// Incrementally collects Gemini/Antigravity request metrics and live running state
/// with zero-seek header gating, coalesced cold-file caching, on-demand idle row unloading,
/// and targeted single-file streaming updates.
final class AntigravityCollector: @unchecked Sendable {
    private struct DataSource {
        let rootPath: String
        let sourceName: String
        let idPrefix: String
        let extraConfigProjectsDir: String?
    }

    private struct ConversationRow {
        let id: String
        let isRunningStatus: Bool
        let lastModifiedEpoch: Double
        let projectID: UInt32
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

    private struct KnownConversationMeta {
        let sourceName: String
        let idPrefix: String
        let cid: String
        let isSubagent: Bool
        let hasDirectRow: Bool
        let isDirectRunning: Bool
        let directLastModifiedEpoch: Double
        let projectID: UInt32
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
    private let coldCache = LocalColdFileCache(name: "antigravity")
    private var trackers = [String: HealthTracker]()
    private var databases = [String: SQLiteQueryCache<ConversationSummarySnapshot>]()
    private let brainListings = DirectoryListings<[String]>()
    private let t3ProviderListings = DirectoryListings<[String]>()
    private let configProjectListings = DirectoryListings<[String: ConfigProjectMeta]>()
    private var projects = [String: Project]()
    private var internedStrings = [String: String]()

    // Incremental single-file state
    private var hasCompletedInitialScan = false
    private var metaByTranscriptPath = [String: KnownConversationMeta]()
    private var activeBatchesByPath = [String: RecordBatch]()
    private var activeSessionsByID = [String: ActiveSession]()
    private var lastHealthSnapshot = [CollectorHealth]()

    private func intern(_ s: String) -> String {
        if s.utf8.count <= 15 { return s }
        if let existing = internedStrings[s] { return existing }
        if internedStrings.count >= 512 { internedStrings.removeAll(keepingCapacity: true) }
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

    var hasResidentColdMemory: Bool {
        coldCache.hasResidentRows
    }

    @discardableResult
    func evictIdleColdMemory() -> CollectorSnapshot {
        coldCache.evictRowsForIdle()
        internedStrings.removeAll(keepingCapacity: false)
        projects.removeAll(keepingCapacity: false)
        return assembleSnapshot()
    }

    func hydrateColdMemoryIfNeeded() -> CollectorSnapshot? {
        guard coldCache.hydrateRowsIfNeeded() else { return nil }
        return assembleSnapshot()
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

    func collect(changedPaths: Set<String>? = nil) -> CollectorSnapshot {
        coldCache.loadIfNeeded()

        if hasCompletedInitialScan,
           let targets = changedPaths,
           !targets.isEmpty,
           targets.allSatisfy({ metaByTranscriptPath[$0] != nil }) {
            let now = Date()
            let pool = AIInternPool.shared
            for path in targets {
                guard let meta = metaByTranscriptPath[path] else { continue }
                let log = tracker(meta.sourceName + " 日志")
                _ = processTranscript(
                    transcriptPath: path,
                    meta: meta,
                    now: now,
                    pool: pool,
                    log: log
                )
            }
            return assembleSnapshot()
        }

        let fm = FileManager.default
        var seenFiles = Set<String>()
        var activeTailFiles = Set<String>()
        metaByTranscriptPath.removeAll(keepingCapacity: true)
        activeBatchesByPath.removeAll(keepingCapacity: true)
        activeSessionsByID.removeAll(keepingCapacity: true)

        let sources = discoverSources()
        let baseConfigProjects = loadConfigProjects(from: configProjectsDir)
        let pool = AIInternPool.shared

        var health = [CollectorHealth]()
        for source in sources {
            let log = tracker(source.sourceName + " 日志")
            log.begin()
            var sourceHasData = false
            defer { health.append(log.finish(hasData: sourceHasData)) }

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
                let projectID = inheritedRow?.projectID ?? pool.internProject(Self.unassignedProject)

                let meta = KnownConversationMeta(
                    sourceName: source.sourceName,
                    idPrefix: source.idPrefix,
                    cid: cid,
                    isSubagent: isSubagent,
                    hasDirectRow: directRow != nil,
                    isDirectRunning: directRow?.isRunningStatus ?? false,
                    directLastModifiedEpoch: directRow?.lastModifiedEpoch ?? -1,
                    projectID: projectID
                )
                metaByTranscriptPath[transcriptPath] = meta
                seenFiles.insert(transcriptPath)

                let (isActiveTail, hadRecords) = processTranscript(
                    transcriptPath: transcriptPath,
                    meta: meta,
                    now: now,
                    pool: pool,
                    log: log
                )
                if hadRecords { sourceHasData = true }
                if isActiveTail { activeTailFiles.insert(transcriptPath) }
            }
        }

        brainListings.finish()
        t3ProviderListings.finish()
        configProjectListings.finish()
        tails.prune(activeTailFiles)
        coldCache.pruneAndFlush(seen: seenFiles)
        hasCompletedInitialScan = true
        lastHealthSnapshot = health
        return assembleSnapshot()
    }

    private func processTranscript(
        transcriptPath: String,
        meta: KnownConversationMeta,
        now: Date,
        pool: AIInternPool,
        log: HealthTracker
    ) -> (isActiveTail: Bool, hadRecords: Bool) {
        let targetProjectID = meta.projectID
        let targetProject = pool.project(for: targetProjectID)
        let stamp = log.read(transcriptPath, optional: true) { try FileStamp(transcriptPath) }

        var isActiveTail = false
        var hadRecords = false
        var hasParsedFile = false
        var parsedLastStepAt: Date = .distantPast
        var parsedLatestModel = "gemini"
        var parsedTotalTokens = 0
        var parsedLatestTPS: Double? = nil

        if let stamp {
            if let settled = coldCache.lookup(transcriptPath, stamp: stamp) {
                if settled.projectID != targetProjectID {
                    coldCache.updateProjectIfNeeded(path: transcriptPath, project: targetProject)
                }
                hadRecords = settled.recordCount > 0
                hasParsedFile = true
                parsedLastStepAt = settled.lastStepAt
                parsedLatestModel = settled.latestModel
                parsedTotalTokens = settled.totalTokens
                parsedLatestTPS = settled.latestTPS
                activeBatchesByPath.removeValue(forKey: transcriptPath)
            } else {
                coldCache.remove(transcriptPath)
                let parsed = log.read(transcriptPath, optional: true) {
                    try tails.read(
                        transcriptPath,
                        stamp: stamp,
                        initial: Transcript.init,
                        shouldConsumeFullLine: { header, t, modified in
                            Self.shouldConsumeLine(header: header, transcript: t, modified: modified)
                        },
                        consume: { t, line, modified in
                            self.consumePlannerLine(line, transcript: t, modified: modified, projectID: targetProjectID)
                        }
                    )
                }
                if let parsed {
                    hasParsedFile = true
                    hadRecords = !parsed.history.rows.isEmpty
                    parsedLastStepAt = parsed.lastStepAt
                    parsedLatestModel = parsed.latestModel
                    parsedTotalTokens = parsed.totalTokens
                    parsedLatestTPS = parsed.latestTPS

                    if parsed.history.rows.first.map({ $0.projectID != targetProjectID }) == true
                        || parsed.history.rows.last.map({ $0.projectID != targetProjectID }) == true {
                        for index in parsed.history.rows.indices {
                            parsed.history.rows[index].projectID = targetProjectID
                        }
                    }

                    let directMod = meta.hasDirectRow ? Date(timeIntervalSince1970: meta.directLastModifiedEpoch) : .distantPast
                    let updatedCheck = max(directMod, parsed.lastStepAt)
                    let ageCheck = now.timeIntervalSince(updatedCheck)
                    let mightBeRunning = (meta.isDirectRunning && ageCheck < 1800)
                        || (!meta.hasDirectRow && ageCheck < 45)

                    if !mightBeRunning
                        && now.timeIntervalSince(stamp.modified) >= 600
                        && tails.settledEntry(transcriptPath) != nil {
                        parsed.pendingRecord = nil
                        coldCache.storeEntry(
                            transcriptPath,
                            stamp: stamp,
                            latestModel: parsed.latestModel,
                            totalTokens: parsed.totalTokens,
                            latestTPS: parsed.latestTPS,
                            lastStepAt: parsed.lastStepAt,
                            project: targetProject,
                            rows: parsed.history.rows
                        )
                        tails.remove(transcriptPath)
                        activeBatchesByPath.removeValue(forKey: transcriptPath)
                    } else {
                        isActiveTail = true
                        if let batch = parsed.history.batch() {
                            activeBatchesByPath[transcriptPath] = batch
                        } else {
                            activeBatchesByPath.removeValue(forKey: transcriptPath)
                        }
                    }
                } else {
                    activeBatchesByPath.removeValue(forKey: transcriptPath)
                }
            }
        } else {
            activeBatchesByPath.removeValue(forKey: transcriptPath)
        }

        let sessionKey = "\(meta.idPrefix)::\(meta.cid)"
        if meta.isSubagent {
            activeSessionsByID.removeValue(forKey: sessionKey)
            return (isActiveTail, hadRecords)
        }

        let directMod = meta.hasDirectRow ? Date(timeIntervalSince1970: meta.directLastModifiedEpoch) : .distantPast
        let updatedAt = max(directMod, parsedLastStepAt)
        if updatedAt == .distantPast {
            activeSessionsByID.removeValue(forKey: sessionKey)
            return (isActiveTail, hadRecords)
        }

        let age = now.timeIntervalSince(updatedAt)
        let isRunning = (meta.isDirectRunning && age < 1800)
            || (!meta.hasDirectRow && hasParsedFile && age < 45)

        if isRunning {
            activeSessionsByID[sessionKey] = ActiveSession(
                id: sessionKey,
                provider: Self.inferProvider(for: parsedLatestModel),
                sourceApp: meta.sourceName,
                title: "",
                model: parsedLatestModel,
                state: .running(detail: "运行中"),
                updatedAt: updatedAt,
                totalTokens: parsedTotalTokens,
                latestTPS: parsedLatestTPS,
                project: targetProject
            )
        } else {
            activeSessionsByID.removeValue(forKey: sessionKey)
        }

        return (isActiveTail, hadRecords)
    }

    private func assembleSnapshot() -> CollectorSnapshot {
        var batches = [RecordBatch]()
        batches.reserveCapacity(1 + activeBatchesByPath.count)
        if let coldBatch = coldCache.coalescedBatch() {
            batches.append(coldBatch)
        }
        batches.append(contentsOf: activeBatchesByPath.values)
        return CollectorSnapshot(
            batches: batches,
            sessions: Array(activeSessionsByID.values),
            health: lastHealthSnapshot
        )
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
            let internPool = AIInternPool.shared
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
                    isRunningStatus: r.status == "CASCADE_RUN_STATUS_RUNNING",
                    lastModifiedEpoch: r.lastModified.timeIntervalSince1970,
                    projectID: internPool.internProject(resolvedProject)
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

    private static func extractHeaderTimestamp(from head: Data) -> Date? {
        let slice = head.prefix(320)
        guard let keyRange = slice.range(of: createdAtMarker) else { return nil }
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

    private static func shouldConsumeLine(header: Data, transcript t: Transcript, modified: Date) -> Bool {
        if header.prefix(280).range(of: plannerMarker) != nil {
            return true
        }
        if let index = t.pendingRecord {
            if let date = extractHeaderTimestamp(from: header) {
                let dt = date.timeIntervalSince1970 - t.history.rows[index].timestampEpoch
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
            t.lastStepAt = extractHeaderTimestamp(from: header) ?? modified
        }
        return false
    }

    private func consumePlannerLine(_ line: Data, transcript t: Transcript, modified: Date, projectID: UInt32) {
        guard let env = try? decoder.decode(PlannerLineEnvelope.self, from: line) else { return }
        let date = env.created_at.flatMap(AIFormatters.parseISO8601)
        if let index = t.pendingRecord, let date {
            let dt = date.timeIntervalSince1970 - t.history.rows[index].timestampEpoch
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
        let modelID = AIInternPool.shared.internModel(t.latestModel)
        t.history.rows.append(RequestRecord(
            provider: Self.inferProvider(for: t.latestModel),
            modelID: modelID,
            timestampEpoch: t.lastStepAt.timeIntervalSince1970,
            inputTokens: input,
            cachedTokens: cached,
            outputTokens: output,
            tpsRaw: -1,
            hostID: 0,
            projectID: projectID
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
