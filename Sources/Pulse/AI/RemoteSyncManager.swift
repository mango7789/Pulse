import Combine
import CryptoKit
import Foundation
import zlib

struct RemoteHostStatus {
    let host: String
    var enabled: Bool
    var isSyncing = false
    var lastSyncAt: Date?
    var lastError: String?
    var payloadBytes = 0
    var recordCount = 0
}

private struct RemoteError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct RemoteResult: Sendable {
    let snapshot: CollectorSnapshot
    let etag: String?
    let date: Date
    let bytes: Int
    let recordCount: Int
}

@MainActor
final class RemoteSyncManager: ObservableObject {
    private static let defaultHosts: [String] = []
    private let defaults: UserDefaults?
    private var custom: [String]
    private var enabled: [String]
    private var loaded = Set<String>()
    private var generations = [String: Int]()
    private var inFlight = Set<String>()
    private var pending = [String]()
    private var retries = [String: (delay: TimeInterval, after: Date)]()
    private var etags = [String: String]()
    private var snapshots = [String: CollectorSnapshot]()
    private var started = false
    private var isPaused = false
    private var timer: Timer?
    @Published private(set) var statuses: [RemoteHostStatus]
    var onUpdate: (() -> Void)?

    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        let saved: [String]
        let savedCustom: [String]
        if let defaults {
            saved = defaults.object(forKey: "remoteHosts") == nil
                ? Self.defaultHosts : defaults.stringArray(forKey: "remoteHosts") ?? []
            savedCustom = defaults.stringArray(forKey: "customRemoteHosts") ?? []
        } else {
            let cfg = PulseConfigStore.shared.config.remotes
            saved = cfg.enabledHosts
            savedCustom = cfg.customHosts
        }
        let initialEnabled = Self.unique(saved)
        let initialCustom = Self.unique(savedCustom)
        enabled = initialEnabled
        custom = initialCustom
        let candidates = Self.unique(Self.defaultHosts + initialEnabled + initialCustom)
        statuses = candidates.map { RemoteHostStatus(host: $0, enabled: initialEnabled.contains($0)) }
    }

    func applyExternalConfig(_ cfg: PulseConfig) {
        guard defaults == nil else { return }
        let nextCustom = Self.unique(cfg.remotes.customHosts)
        let nextEnabled = Self.unique(cfg.remotes.enabledHosts)
        guard nextCustom != custom || nextEnabled != enabled else { return }

        custom = nextCustom
        let enabledSet = Set(nextEnabled)
        for host in Self.unique(nextEnabled + nextCustom) where !statuses.contains(where: { $0.host == host }) {
            statuses.append(RemoteHostStatus(host: host, enabled: false))
        }
        enabled = nextEnabled
        for i in statuses.indices {
            let host = statuses[i].host
            let shouldEnable = enabledSet.contains(host)
            if statuses[i].enabled != shouldEnable {
                statuses[i].enabled = shouldEnable
                generations[host, default: 0] += 1
                if !shouldEnable {
                    pending.removeAll { $0 == host }
                    retries.removeValue(forKey: host)
                    snapshots.removeValue(forKey: host)
                    etags.removeValue(forKey: host)
                    loaded.remove(host)
                }
            }
        }
        updateTimer()
        onUpdate?()
        if started && !enabled.isEmpty {
            enqueue(enabled)
        }
    }

    var enabledHosts: [String] { enabled }
    var cachedSnapshots: [CollectorSnapshot] { enabled.compactMap { snapshots[$0] } }

    var hasResidentColdMemory: Bool {
        snapshots.values.contains { snap in
            snap.batches.contains { !$0.isDeferredColdPlaceholder && !$0.records.isEmpty }
        }
    }

    func evictIdleColdMemory() {
        guard hasResidentColdMemory else { return }
        for (host, snap) in snapshots {
            let needsEvict = snap.batches.contains { !$0.isDeferredColdPlaceholder && !$0.records.isEmpty }
            guard needsEvict else { continue }
            let placeholders = snap.batches.map {
                RecordBatch(revision: $0.revision, records: [], isDeferredColdPlaceholder: true)
            }
            snapshots[host] = CollectorSnapshot(
                batches: placeholders,
                sessions: snap.sessions,
                codexQuota: snap.codexQuota,
                quotaSamples: snap.quotaSamples,
                health: snap.health
            )
        }
    }

    @discardableResult
    func hydrateColdMemoryIfNeeded() -> Bool {
        var changed = false
        for host in enabled {
            guard let existing = snapshots[host] else { continue }
            let needsLoad = existing.batches.contains(where: \.isDeferredColdPlaceholder)
            guard needsLoad, let records = try? RemoteTransport.loadRecordsFast(host) else { continue }
            let preservedRev = existing.batches.first?.revision ?? UUID()
            let restoredBatches = records.isEmpty
                ? [RecordBatch]()
                : [RecordBatch(revision: preservedRev, records: records, isDeferredColdPlaceholder: false)]
            snapshots[host] = CollectorSnapshot(
                batches: restoredBatches,
                sessions: existing.sessions,
                codexQuota: existing.codexQuota,
                quotaSamples: existing.quotaSamples,
                health: existing.health
            )
            changed = true
        }
        return changed
    }

    // An hourly bucket has one representative timestamp. Only shift the rolling 24h cutoff
    // for hosts synced within the last 2 hours so stale offline caches never pollute "Today".
    var rollingDayStarts: [String: Date] {
        let now = Date()
        let wallCutoff = now.addingTimeInterval(-86400)
        let maxClockSkew = now.addingTimeInterval(-86400 - 3600)
        var starts = [String: Date]()
        for status in statuses where etags[status.host] != nil {
            if let syncAt = status.lastSyncAt, now.timeIntervalSince(syncAt) <= 7200 {
                starts[status.host] = max(maxClockSkew, syncAt.addingTimeInterval(-86400))
            } else {
                starts[status.host] = wallCutoff
            }
        }
        return starts
    }

    // Shell-safe aliases also make the clipboard's "ssh <host>" directly usable.
    nonisolated static func validHost(_ host: String) -> Bool {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-@+:")
        return !host.isEmpty && host.utf8.count <= 120 && host != "." && host != ".."
            && !host.hasPrefix("-") && host.unicodeScalars.allSatisfy(allowed.contains)
    }

    nonisolated private static func unique(_ hosts: [String]) -> [String] {
        var seen = Set<String>()
        return hosts.filter { validHost($0) && seen.insert($0).inserted }
    }

    nonisolated static func discover(_ config: String) -> [String] {
        var hosts = [String]()
        var block = [String]()
        var localForward = false
        for line in config.components(separatedBy: .newlines) {
            let directive = line.prefix { $0 != "#" }
            let parts = directive.split { $0.isWhitespace || $0 == "=" }
            guard let key = parts.first?.lowercased() else { continue }
            if key == "host" || key == "match" {
                if !localForward { hosts += block }
                block = key == "host" ? parts.dropFirst().map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"'")) } : []
                localForward = false
            } else if key == "localforward" { localForward = true }
        }
        if !localForward { hosts += block }
        return unique(hosts.filter { $0.lowercased() != "github.com" })
    }

    func start() {
        guard !started else { return }
        started = true
        Task {
            let hosts = await Task.detached(priority: .utility) {
                let config = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh/config")
                return Self.discover((try? String(contentsOf: config, encoding: .utf8)) ?? "")
            }.value
            let known = Set(statuses.map(\.host))
            statuses += hosts.filter { !known.contains($0) }.map { RemoteHostStatus(host: $0, enabled: false) }
        }
        syncNow()
        updateTimer()
    }

    private func updateTimer() {
        guard started && !isPaused && !enabled.isEmpty else {
            timer?.invalidate()
            timer = nil
            return
        }
        guard timer == nil else { return }
        timer = .scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.enqueueDueHosts() }
        }
        timer?.tolerance = 60
    }

    func setPaused(_ paused: Bool) {
        guard isPaused != paused else { return }
        isPaused = paused
        if paused {
            pending.removeAll()
            timer?.invalidate()
            timer = nil
        } else {
            updateTimer()
            syncIfStale(minInterval: 300)
        }
    }

    func stop() {
        started = false
        pending.removeAll()
        timer?.invalidate()
        timer = nil
    }

    func addHost(_ host: String) {
        guard Self.validHost(host) else { return }
        if !custom.contains(host) {
            custom.append(host)
            if let defaults {
                defaults.set(custom, forKey: "customRemoteHosts")
            } else {
                let snapshot = custom
                PulseConfigStore.shared.update { $0.remotes.customHosts = snapshot }
            }
        }
        if !statuses.contains(where: { $0.host == host }) {
            statuses.append(RemoteHostStatus(host: host, enabled: false))
        }
        setEnabled(true, host: host)
    }

    func setEnabled(_ flag: Bool, host: String) {
        guard let index = statuses.firstIndex(where: { $0.host == host }), statuses[index].enabled != flag else { return }
        generations[host, default: 0] += 1
        statuses[index].enabled = flag
        if flag { enabled.append(host) } else { enabled.removeAll { $0 == host } }
        if let defaults {
            defaults.set(enabled, forKey: "remoteHosts")
        } else {
            let snapshot = enabled
            PulseConfigStore.shared.update { $0.remotes.enabledHosts = snapshot }
        }
        updateTimer()
        onUpdate?()
        if flag { enqueue([host]) }
        else {
            pending.removeAll { $0 == host }
            retries.removeValue(forKey: host)
            snapshots.removeValue(forKey: host)
            etags.removeValue(forKey: host)
            loaded.remove(host)
        }
    }

    func syncNow() { enqueue(enabled) }

    func syncIfStale(minInterval: TimeInterval = 60) {
        guard started && !isPaused && !enabled.isEmpty else { return }
        let now = Date()
        let due = enabled.filter { host in
            if let retry = retries[host], retry.after > now { return false }
            if let last = statuses.first(where: { $0.host == host })?.lastSyncAt,
               now.timeIntervalSince(last) < minInterval {
                return false
            }
            return true
        }
        enqueue(due)
    }

    private func enqueueDueHosts() {
        let now = Date()
        enqueue(enabled.filter { (retries[$0]?.after ?? .distantPast) <= now })
    }

    private func enqueue(_ hosts: [String]) {
        guard !isPaused else { return }
        for host in hosts where !pending.contains(host) && !inFlight.contains(host) { pending.append(host) }
        drain()
    }

    private func drain() {
        while inFlight.count < 2 && !pending.isEmpty {
            let host = pending.removeFirst()
            if enabled.contains(host) { sync(host) }
        }
    }

    private func apply(_ result: RemoteResult, host: String, index: Int) {
        etags[host] = result.etag
        snapshots[host] = result.snapshot
        statuses[index].lastSyncAt = result.date
        statuses[index].payloadBytes = result.bytes
        statuses[index].recordCount = result.recordCount
        statuses[index].lastError = nil
    }

    private func sync(_ host: String) {
        guard inFlight.insert(host).inserted, let index = statuses.firstIndex(where: { $0.host == host }) else { return }
        statuses[index].isSyncing = true
        let generation = generations[host, default: 0]
        let first = loaded.insert(host).inserted
        Task {
            if first, let cached = await Task.detached(priority: .utility, operation: {
                try? RemoteTransport.load(host)
            }).value, statuses[index].enabled, generations[host, default: 0] == generation {
                apply(cached, host: host, index: index)
                onUpdate?()
            }
            defer {
                statuses[index].isSyncing = false
                inFlight.remove(host)
                if timer != nil, statuses[index].enabled, generations[host, default: 0] != generation {
                    enqueue([host])
                } else { drain() }
            }
            guard statuses[index].enabled, generations[host, default: 0] == generation else { return }
            do {
                let result = try await RemoteTransport.fetch(host, etag: etags[host])
                guard statuses[index].enabled, generations[host, default: 0] == generation else { return }
                if let result {
                    apply(result, host: host, index: index)
                    onUpdate?()
                } else {
                    statuses[index].lastSyncAt = Date()
                    statuses[index].lastError = nil
                }
                retries.removeValue(forKey: host)
            } catch {
                guard statuses[index].enabled, generations[host, default: 0] == generation else { return }
                let delay = min((retries[host]?.delay ?? 30) * 2, 900)
                retries[host] = (delay, Date().addingTimeInterval(delay))
                statuses[index].lastError = error.localizedDescription
            }
        }
    }

    // CLI entry point. Disk-only, with no timers or SSH processes.
    func loadOffline() {
        for (index, status) in statuses.enumerated() where status.enabled {
            do { apply(try RemoteTransport.load(status.host), host: status.host, index: index) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile { continue }
            catch { statuses[index].lastError = error.localizedDescription }
        }
    }
}

enum RemoteTransport {
    private static let collectorRevision = SHA256.hash(data: Data(RemoteCollectorScript.source.utf8))
        .prefix(12).map { String(format: "%02x", $0) }.joined()

    static func cacheURL(_ host: String) -> URL {
        let alphabet = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        let safe: String
        if host != ".", host != "..", !host.hasPrefix("_ssh_"), host.unicodeScalars.allSatisfy(alphabet.contains) {
            safe = host
        } else {
            // Reserve a separate namespace for punctuation, including user@host and IPv6.
            safe = "_ssh_" + SHA256.hash(data: Data(host.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        let baseCaches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches")
        return baseCaches.appendingPathComponent("Pulse/remotes")
            .appendingPathComponent(safe).appendingPathComponent("snapshot.json.gz")
    }

    static func recordsBinURL(for gzURL: URL) -> URL {
        gzURL.deletingLastPathComponent().appendingPathComponent("records_v1.bin")
    }

    static func load(_ host: String) throws -> RemoteResult {
        let gzURL = cacheURL(host)
        guard let result = try decode(Data(contentsOf: gzURL, options: .mappedIfSafe), host: host) else {
            throw RemoteError("本地缓存缺少完整快照")
        }
        let binURL = recordsBinURL(for: gzURL)
        if !FileManager.default.fileExists(atPath: binURL.path) {
            try? encodeBinaryRecords(result.snapshot.records).write(to: binURL, options: .atomic)
        }
        return result
    }

    static func loadRecordsFast(_ host: String) throws -> [RequestRecord] {
        let gzURL = cacheURL(host)
        let binURL = recordsBinURL(for: gzURL)
        if let gzStamp = try? FileStamp(gzURL.path),
           let binStamp = try? FileStamp(binURL.path),
           binStamp.modified >= gzStamp.modified,
           let binData = try? Data(contentsOf: binURL, options: .mappedIfSafe),
           let decoded = decodeBinaryRecords(binData, host: host) {
            return decoded
        }
        let full = try load(host)
        try? encodeBinaryRecords(full.snapshot.records).write(to: binURL, options: .atomic)
        return full.snapshot.records
    }

    static func fetch(_ host: String, etag: String?) async throws -> RemoteResult? {
        // Blocking pipe reads get a GCD worker, independent of Swift's cooperative pool.
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result { try receive(host, etag: etag) })
            }
        }
    }

    private static func receive(_ host: String, etag: String?) throws -> RemoteResult? {
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: temp) }
        // File-backed stdin/stderr avoid SIGPIPE on connection refusal and pipe deadlocks.
        let script = temp.appendingPathComponent("collector.py")
        try Data(RemoteCollectorScript.source.utf8).write(to: script)
        let input = try FileHandle(forReadingFrom: script)
        defer { try? input.close() }
        let diagnostic = temp.appendingPathComponent("stderr")
        try Data().write(to: diagnostic)
        let errors = try FileHandle(forWritingTo: diagnostic)
        defer { try? errors.close() }

        let ssh = Process()
        ssh.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        let zone = TimeZone.current.identifier
        // SSH joins command arguments into a remote shell command.
        let quotedZone = "'" + zone.replacingOccurrences(of: "'", with: "'\\''") + "'"
        ssh.arguments = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=6", "-o", "StrictHostKeyChecking=accept-new",
                         "-o", "ClearAllForwardings=yes", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=2",
                         host, "PULSE_REV=" + collectorRevision, "PULSE_TZ=" + quotedZone, "python3", "-"] + (etag.map { [$0] } ?? [])
        let output = Pipe()
        ssh.standardInput = input
        ssh.standardOutput = output
        ssh.standardError = errors
        try ssh.run()
        let data = try output.fileHandleForReading.readToEnd() ?? Data()
        ssh.waitUntilExit()
        guard ssh.terminationStatus == 0 else {
            let stderr = (try? String(contentsOf: diagnostic, encoding: .utf8)) ?? ""
            let last = stderr.split(whereSeparator: \.isNewline).last
            throw RemoteError(last.map { String($0.prefix(180)) } ?? "SSH 退出码 \(ssh.terminationStatus)")
        }
        return try accept(data, host: host, etag: etag, file: cacheURL(host))
    }

    static func accept(_ data: Data, host: String, etag: String?, file: URL) throws -> RemoteResult? {
        guard let result = try decode(data, host: host) else {
            guard etag != nil else { throw RemoteError("首次同步缺少完整快照") }
            return nil
        }
        let fm = FileManager.default
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
        try? encodeBinaryRecords(result.snapshot.records).write(to: recordsBinURL(for: file), options: .atomic)
        return result
    }

    private static let binaryMagic: UInt64 = 0x504C5352_4D543031 // "PLSRMT01"

    private static func encodeBinaryRecords(_ records: [RequestRecord]) -> Data {
        let pool = AIInternPool.shared
        var strings: [String] = []
        var strIdx: [String: UInt32] = [:]
        func intern(_ s: String) -> UInt32 {
            if let hit = strIdx[s] { return hit }
            let idx = UInt32(strings.count)
            strings.append(s)
            strIdx[s] = idx
            return idx
        }
        func internOpt(_ s: String?) -> UInt32 {
            guard let s else { return UInt32.max }
            return intern(s)
        }

        var modelMap: [UInt32: UInt32] = [:]
        var projMap: [UInt32: (UInt32, UInt32)] = [:]
        for r in records {
            if modelMap[r.modelID] == nil {
                modelMap[r.modelID] = intern(pool.model(for: r.modelID))
            }
            if projMap[r.projectID] == nil {
                let p = pool.project(for: r.projectID)
                projMap[r.projectID] = (internOpt(p.projectPath), internOpt(p.customName))
            }
        }

        var out = Data()
        out.reserveCapacity(64 + strings.count * 24 + records.count * 64)
        func put<T>(_ value: T) {
            var v = value
            withUnsafeBytes(of: &v) { out.append(contentsOf: $0) }
        }
        func putStr(_ s: String) {
            let u = s.utf8
            put(UInt32(u.count).littleEndian)
            out.append(contentsOf: u)
        }

        put(binaryMagic.littleEndian)
        put(UInt32(strings.count).littleEndian)
        for s in strings { putStr(s) }
        put(UInt32(records.count).littleEndian)
        for r in records {
            let pTag: UInt8 = (r.provider == .gpt) ? 0 : ((r.provider == .gemini) ? 1 : 2)
            put(pTag)
            put((modelMap[r.modelID] ?? 0).littleEndian)
            put(r.timestampEpoch.bitPattern.littleEndian)
            put(Int64(r.inputTokens).littleEndian)
            put(Int64(r.cachedTokens).littleEndian)
            put(Int64(r.outputTokens).littleEndian)
            put(r.rawTPS.bitPattern.littleEndian)
            let pair = projMap[r.projectID] ?? (UInt32.max, UInt32.max)
            put(pair.0.littleEndian)
            put(pair.1.littleEndian)
            put(Int32(clamping: r.requestCount).littleEndian)
            put(UInt8(r.isDetail ? 1 : 0))
            put(Int32(clamping: r.measuredRequestCount ?? 0).littleEndian)
            put(Int64(r.billableCachedTokens ?? -1).littleEndian)
            if let last = r.lastMeasuredTPS {
                put(last.date.timeIntervalSince1970.bitPattern.littleEndian)
                put(Float(last.value).bitPattern.littleEndian)
            } else {
                put(UInt64(0).littleEndian)
                put(UInt32(0).littleEndian)
            }
        }
        return out
    }

    private static func decodeBinaryRecords(_ data: Data, host: String) -> [RequestRecord]? {
        var offset = 0
        let count = data.count
        let pool = AIInternPool.shared
        let hostID = pool.internHost(host)

        func readU8() -> UInt8? {
            guard offset + 1 <= count else { return nil }
            defer { offset += 1 }
            return data[data.startIndex + offset]
        }
        func readU32() -> UInt32? {
            guard offset + 4 <= count else { return nil }
            var v: UInt32 = 0
            _ = withUnsafeMutableBytes(of: &v) { data.copyBytes(to: $0, from: (data.startIndex + offset)..<(data.startIndex + offset + 4)) }
            offset += 4
            return UInt32(littleEndian: v)
        }
        func readI32() -> Int32? { readU32().map { Int32(bitPattern: $0) } }
        func readU64() -> UInt64? {
            guard offset + 8 <= count else { return nil }
            var v: UInt64 = 0
            _ = withUnsafeMutableBytes(of: &v) { data.copyBytes(to: $0, from: (data.startIndex + offset)..<(data.startIndex + offset + 8)) }
            offset += 8
            return UInt64(littleEndian: v)
        }
        func readI64() -> Int64? { readU64().map { Int64(bitPattern: $0) } }
        func readStr() -> String? {
            guard let len32 = readU32() else { return nil }
            let len = Int(len32)
            guard len >= 0, offset + len <= count else { return nil }
            let slice = data[(data.startIndex + offset)..<(data.startIndex + offset + len)]
            offset += len
            return String(data: slice, encoding: .utf8)
        }

        guard readU64() == binaryMagic,
              let strCount32 = readU32(), strCount32 <= 200_000 else { return nil }
        let strCount = Int(strCount32)
        var strings: [String] = []
        strings.reserveCapacity(strCount)
        for _ in 0..<strCount {
            guard let s = readStr() else { return nil }
            strings.append(s)
        }

        var strToModel: [UInt32?] = Array(repeating: nil, count: strCount)
        func modelID(_ idx: UInt32) -> UInt32? {
            let i = Int(idx)
            guard i >= 0, i < strCount else { return nil }
            if let hit = strToModel[i] { return hit }
            let id = pool.internModel(strings[i])
            strToModel[i] = id
            return id
        }

        var pairToProj: [UInt64: UInt32] = [:]
        func projID(_ pIdx: UInt32, _ cIdx: UInt32) -> UInt32? {
            let p: String?
            if pIdx == UInt32.max { p = nil }
            else {
                guard Int(pIdx) < strCount else { return nil }
                p = strings[Int(pIdx)]
            }
            let c: String?
            if cIdx == UInt32.max { c = nil }
            else {
                guard Int(cIdx) < strCount else { return nil }
                c = strings[Int(cIdx)]
            }
            let key = (UInt64(pIdx) << 32) | UInt64(cIdx)
            if let hit = pairToProj[key] { return hit }
            let id = pool.internProject(Project(projectPath: p, customName: c))
            pairToProj[key] = id
            return id
        }

        guard let recCount32 = readU32(), recCount32 <= 2_000_000 else { return nil }
        let recCount = Int(recCount32)
        var rows: [RequestRecord] = []
        rows.reserveCapacity(recCount)

        for _ in 0..<recCount {
            guard let pTag = readU8(),
                  let mIdx = readU32(),
                  let mID = modelID(mIdx),
                  let tsBits = readU64(),
                  let inp = readI64(),
                  let cached = readI64(),
                  let out = readI64(),
                  let tpsBits = readU32(),
                  let pIdx = readU32(),
                  let cIdx = readU32(),
                  let prID = projID(pIdx, cIdx),
                  let reqCnt = readI32(),
                  let detailFlag = readU8(),
                  let measCnt = readI32(),
                  let billCached = readI64(),
                  let lastEpochBits = readU64(),
                  let lastValBits = readU32() else { return nil }

            let prov: AIProvider
            switch pTag {
            case 0: prov = .gpt
            case 1: prov = .gemini
            case 2: prov = .claude
            default: return nil
            }

            var rec = RequestRecord(
                provider: prov,
                modelID: mID,
                timestampEpoch: Double(bitPattern: tsBits),
                inputTokens: Int(inp),
                cachedTokens: Int(cached),
                outputTokens: Int(out),
                tpsRaw: Float(bitPattern: tpsBits),
                hostID: hostID,
                projectID: prID
            )
            rec.requestCount = Int(reqCnt)
            rec.isDetail = (detailFlag == 1)
            if measCnt > 0 { rec.measuredRequestCount = Int(measCnt) }
            if billCached >= 0 { rec.billableCachedTokens = Int(billCached) }
            let lastEpoch = Double(bitPattern: lastEpochBits)
            if lastEpoch > 0 {
                rec.lastMeasuredTPS = (Date(timeIntervalSince1970: lastEpoch), Double(Float(bitPattern: lastValBits)))
            }
            rows.append(rec)
        }
        return rows
    }

    private static func decode(_ data: Data, host: String) throws -> RemoteResult? {
        try autoreleasepool {
            let decoder = JSONDecoder()
            decoder.userInfo[RemotePayload.hostKey] = host
            let inflated = try inflateGzip(data)
            let payload = try decoder.decode(RemotePayload.self, from: inflated)
            return payload.result(bytes: data.count)
        }
    }

    private static func inflateGzip(_ data: Data) throws -> Data {
        let invalid = RemoteError("无效的 gzip 快照")
        guard !data.isEmpty, let size = uInt(exactly: data.count) else { throw invalid }
        var stream = z_stream()
        guard inflateInit2_(&stream, 15 + 16, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw invalid }
        defer { inflateEnd(&stream) }
        return try data.withUnsafeBytes { input in
            stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = size
            var result = Data()
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let status = buffer.withUnsafeMutableBufferPointer { out in
                    stream.next_out = out.baseAddress
                    stream.avail_out = uInt(out.count)
                    return inflate(&stream, Z_NO_FLUSH)
                }
                guard status == Z_OK || status == Z_STREAM_END else { throw invalid }
                result.append(contentsOf: buffer.prefix(buffer.count - Int(stream.avail_out)))
                if status == Z_STREAM_END {
                    guard stream.avail_in == 0 else { throw invalid }
                    return result
                }
            }
        }
    }
}

private enum RemotePayload: Decodable {
    static let hostKey = CodingUserInfoKey(rawValue: "remoteHost")!
    enum Keys: String, CodingKey { case v, ts, r, s, e, u, tpsCounts, billableCache, latestTPS }
    case unchanged
    case snapshot(CollectorSnapshot, Date, String?)

    func result(bytes: Int) -> RemoteResult? {
        guard case let .snapshot(snapshot, date, etag) = self else { return nil }
        return RemoteResult(snapshot: snapshot, etag: etag, date: date, bytes: bytes, recordCount: snapshot.records.requestCount)
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Keys.self)
        let version = try fields.decode(Int.self, forKey: .v)
        guard (1...2).contains(version), let host = decoder.userInfo[Self.hostKey] as? String else {
            throw RemoteError("不支持的远程快照版本")
        }
        if version == 2, try fields.decodeIfPresent(Int.self, forKey: .u) == 1 {
            self = .unchanged
            return
        }
        var tag: String?
        if version == 2 {
            let value = try fields.decode(String.self, forKey: .e)
            guard (1...64).contains(value.utf8.count), value.utf8.allSatisfy({
                (48...57).contains($0) || (97...102).contains($0)
            }) else { throw RemoteError("无效的快照 ETag") }
            tag = value
        }
        let latest = try fields.decodeIfPresent([String: [Double]].self, forKey: .latestTPS) ?? [:]
        let samples = try fields.decodeIfPresent([String: Int].self, forKey: .tpsCounts) ?? [:]
        let billed = try fields.decodeIfPresent([String: Int].self, forKey: .billableCache) ?? [:]
        let date = try Date(timeIntervalSince1970: fields.decode(Double.self, forKey: .ts))
        var internedStrings: [String: String] = [:]
        func intern(_ s: String) -> String {
            if s.utf8.count <= 15 { return s }
            if let existing = internedStrings[s] { return existing }
            internedStrings[s] = s
            return s
        }
        let internedHost = intern(host)

        let prefix = "remote:\(internedHost):"
        func provider(_ row: inout UnkeyedDecodingContainer) throws -> AIProvider {
            switch try row.decode(String.self) {
            case "G": return .gpt
            case "M": return .gemini
            case "C": return .claude
            default: throw RemoteError("无效的远程数据来源")
            }
        }
        var projectCache: [String: Project] = [:]
        func project(_ row: inout UnkeyedDecodingContainer) throws -> Project {
            let rawPath = try row.decodeIfPresent(String.self)
            let rawName = try row.decode(String.self)
            let cacheKey = (rawPath ?? "") + "\u{1F}" + rawName
            if let existing = projectCache[cacheKey] { return existing }
            let path = rawPath.map { intern("remote://\(internedHost)" + ($0.hasPrefix("/") ? "" : "/") + $0) }
            let proj = Project(projectPath: path, customName: intern(rawName))
            projectCache[cacheKey] = proj
            return proj
        }

        var requests = try fields.nestedUnkeyedContainer(forKey: .r)
        var records = [RequestRecord]()
        if let est = requests.count { records.reserveCapacity(est) }
        while !requests.isAtEnd {
            var r = try requests.nestedUnkeyedContainer()
            let id = try r.decode(String.self)
            let prov = try provider(&r)
            _ = try r.decode(String.self) // sourceApp
            let model = intern(try r.decode(String.self))
            let timestamp = try Date(timeIntervalSince1970: r.decode(Double.self))
            let inputTokens = try r.decode(Int.self)
            let cachedTokens = try r.decode(Int.self)
            let outputTokens = try r.decode(Int.self)
            _ = try r.decode(Int.self) // reasoningTokens
            _ = try r.decodeIfPresent(Double.self) // durationSec
            let tps = try r.decodeIfPresent(Double.self)
            _ = try r.decode(String.self) // sessionId
            _ = try r.decode(String.self) // sessionTitle
            let proj = try project(&r)
            let resolvedProv: AIProvider = (prov == .gemini && model.lowercased().contains("claude")) ? .claude : prov
            var record = RequestRecord(
                provider: resolvedProv,
                model: model,
                timestamp: timestamp,
                inputTokens: inputTokens,
                cachedTokens: cachedTokens,
                outputTokens: outputTokens,
                tps: tps,
                host: internedHost,
                project: proj
            )
            if version == 2 {
                record.requestCount = try r.decode(Int.self)
                let detail = try r.decode(Int.self)
                guard record.requestCount >= 1, detail == 0 || (detail == 1 && record.requestCount == 1) else {
                    throw RemoteError("无效的远程请求计数")
                }
                record.isDetail = detail == 1
                if let sample = latest[id] {
                    guard sample.count == 2 else { throw RemoteError("无效的最近 TPS") }
                    record.lastMeasuredTPS = (Date(timeIntervalSince1970: sample[0]), sample[1])
                }
                if let n = samples[id] {
                    guard record.tps != nil, (1...record.requestCount).contains(n) else {
                        throw RemoteError("无效的 TPS 样本数")
                    }
                    record.measuredRequestCount = n
                }
                if let cached = billed[id] {
                    guard cached >= 0, cached <= min(record.cachedTokens, record.inputTokens) else {
                        throw RemoteError("无效的计费缓存数")
                    }
                    record.billableCachedTokens = cached
                }
            }
            records.append(record)
        }
        var summaries = try fields.nestedUnkeyedContainer(forKey: .s)
        var sessions = [ActiveSession]()
        while !summaries.isAtEnd {
            var r = try summaries.nestedUnkeyedContainer()
            let rawId = try r.decode(String.self)
            let source = try provider(&r)
            let app = try r.decode(String.self)
            let title = try r.decode(String.self)
            let model = try r.decode(String.self)
            let stateKind = try r.decode(String.self)
            if stateKind == "running" {
                let detail = try r.decode(String.self)
                let updatedAt = Date(timeIntervalSince1970: try r.decode(Double.self))
                let totalTok = try r.decode(Int.self)
                let latestTps = try r.decodeIfPresent(Double.self)
                let proj = try project(&r)
                let resolvedSource: AIProvider = (source == .gemini && model.lowercased().contains("claude")) ? .claude : source
                sessions.append(ActiveSession(
                    id: prefix + rawId,
                    provider: resolvedSource,
                    sourceApp: intern(app),
                    title: title,
                    model: intern(model),
                    state: .running(detail: detail),
                    updatedAt: updatedAt,
                    totalTokens: totalTok,
                    latestTPS: latestTps,
                    project: proj,
                    host: internedHost
                ))
            } else {
                if stateKind == "stalled" {
                    _ = try r.decode(Int.self)
                } else {
                    _ = try r.decode(String.self)
                }
                _ = try r.decode(Double.self)
                _ = try r.decode(Int.self)
                _ = try r.decodeIfPresent(Double.self)
                _ = try project(&r)
            }
        }
        self = .snapshot(CollectorSnapshot(records: records, sessions: sessions), date, tag)
    }
}
