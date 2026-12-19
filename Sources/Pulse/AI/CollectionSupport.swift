import Darwin
import Foundation

struct Project: Equatable, Hashable, Sendable {
    let projectPath: String?
    let customName: String?
    var projectName: String {
        if let customName, !customName.isEmpty { return customName }
        return projectPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "未归属"
    }

    init(cwd: String? = nil, projectPath: String?, customName: String? = nil) {
        self.projectPath = projectPath
        self.customName = customName
    }

    static let unknown = Project(projectPath: nil)

    private static let cacheBox = ProjectResolveCache()

    static func resolve(_ raw: String?) -> Project {
        guard let raw, !raw.isEmpty else { return .unknown }
        if let cached = cacheBox.get(raw) { return cached }
        let resolved = resolveUncached(raw)
        cacheBox.set(raw, value: resolved)
        return resolved
    }

    private static func resolveUncached(_ raw: String) -> Project {
        let path = raw.hasPrefix("file:") ? URL(string: raw)?.path : raw
        guard let path, path.hasPrefix("/") else { return .unknown }
        let cwd = URL(fileURLWithPath: path).standardizedFileURL.path
        var dir = URL(fileURLWithPath: cwd).resolvingSymlinksInPath()
        while dir.path != "/" && !dir.path.isEmpty {
            if FileManager.default.fileExists(atPath: dir.appendingPathComponent(".git").path) {
                return Project(projectPath: dir.path)
            }
            dir.deleteLastPathComponent()
        }
        return Project(projectPath: cwd)
    }
}

private final class ProjectResolveCache: @unchecked Sendable {
    private let lock: UnsafeMutablePointer<os_unfair_lock_s>
    private var map: [String: Project] = [:]

    init() {
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock_s())
    }

    deinit {
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    func get(_ key: String) -> Project? {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return map[key]
    }

    func set(_ key: String, value: Project) {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        if map.count >= 2048 {
            map.removeAll(keepingCapacity: true)
        }
        map[key] = value
    }
}

struct CollectorHealth: Sendable {
    enum Status: String, Sendable { case ok, empty, error }
    let source: String
    let status: Status
    let lastSuccess: Date?
    let summary: String?
}

final class HealthTracker {
    let source: String
    private var lastSuccess: Date?
    private var errors = [String]()
    init(_ source: String) { self.source = source }

    func begin() { errors.removeAll(keepingCapacity: true) }
    func report(_ message: String) {
        if errors.count < 5 && !errors.contains(message) { errors.append(message) }
    }
    func read<T>(_ path: String, optional: Bool = false, _ body: () throws -> T) -> T? {
        do { return try body() }
        catch {
            let e = error as NSError
            if optional && e.domain == NSCocoaErrorDomain && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(e.code) { return nil }
            report("\(path) · \(e.localizedDescription)")
            return nil
        }
    }
    func finish(hasData: Bool) -> CollectorHealth {
        if errors.isEmpty && hasData { lastSuccess = Date() }
        return CollectorHealth(source: source, status: errors.isEmpty ? (hasData ? .ok : .empty) : .error,
                               lastSuccess: lastSuccess, summary: errors.isEmpty ? nil : errors.joined(separator: "\n"))
    }
}

/// One stat follows symlinks and avoids constructing a Foundation attribute dictionary.
struct FileStamp: Equatable, Sendable {
    let inode: UInt64
    let size: UInt64
    let device: dev_t
    let changed: timespec
    let seconds: Int
    let nanos: Int
    let type: mode_t
    var modified: Date {
        Date(timeIntervalSince1970: Double(seconds) + Double(nanos) * 1e-9)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.inode == rhs.inode && lhs.device == rhs.device && lhs.size == rhs.size && lhs.type == rhs.type
            && lhs.seconds == rhs.seconds && lhs.nanos == rhs.nanos
            && lhs.changed.tv_sec == rhs.changed.tv_sec && lhs.changed.tv_nsec == rhs.changed.tv_nsec
    }

    init(
        inode: UInt64,
        size: UInt64,
        device: dev_t,
        changed: timespec,
        seconds: Int,
        nanos: Int,
        type: mode_t
    ) {
        self.inode = inode
        self.size = size
        self.device = device
        self.changed = changed
        self.seconds = seconds
        self.nanos = nanos
        self.type = type
    }

    init(_ path: String) throws {
        var info = stat()
        guard stat(path, &info) == 0 else {
            let code = errno
            if code == ENOENT || code == ENOTDIR { throw CocoaError(.fileReadNoSuchFile) }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        device = info.st_dev
        changed = info.st_ctimespec
        inode = info.st_ino
        size = UInt64(info.st_size)
        seconds = info.st_mtimespec.tv_sec
        nanos = info.st_mtimespec.tv_nsec
        type = info.st_mode & S_IFMT
    }
}

/// Directory mtimes change when immediate children are added, removed or renamed.
/// Revalidate each visited directory, including nested historical date folders.
final class DirectoryListings<Value> {
    private var entries = [String: (FileStamp, Value)]()
    private var visited = Set<String>()

    func read(_ path: String, load: () throws -> Value) throws -> Value {
        visited.insert(path)
        let stamp = try FileStamp(path)
        if let entry = entries[path], entry.0 == stamp { return entry.1 }
        let value = try load()
        entries[path] = (stamp, value)
        return value
    }

    func finish() {
        if !entries.keys.allSatisfy(visited.contains) { entries = entries.filter { visited.contains($0.key) } }
        visited.removeAll(keepingCapacity: true)
    }
}

struct TailCursorSnapshot: Sendable {
    let inode: UInt64
    let device: dev_t
    let byteOffset: UInt64
    let boundary: Data
}

/// The cursor commits only through a newline. A short boundary fingerprint detects
/// truncate-and-regrow between polls even when the writer reuses the inode.
/// Supports 384-byte line-header gating and disk checkpoint seeding so multi-hundred-MB active logs
/// resume instantaneously from their last committed byte offset on restart.
final class JSONLTails<State> {
    private static var headerGateBytes: Int { 384 }

    private struct Entry {
        var state: State
        var stamp: FileStamp
        var byteOffset: UInt64
        var boundary: Data
        var partialBoundary: Data
    }

    private var files = [String: Entry]()

    func prune(_ seen: Set<String>) {
        if !files.keys.allSatisfy(seen.contains) { files = files.filter { seen.contains($0.key) } }
    }

    func remove(_ path: String) {
        files.removeValue(forKey: path)
    }

    func hasEntry(_ path: String) -> Bool {
        files[path] != nil
    }

    func cached(_ path: String) -> State? { files[path]?.state }

    func settledEntry(_ path: String) -> (stamp: FileStamp, state: State)? {
        guard let e = files[path], e.byteOffset == e.stamp.size else { return nil }
        return (e.stamp, e.state)
    }

    func cursorSnapshot(_ path: String) -> (cursor: TailCursorSnapshot, state: State)? {
        guard let e = files[path], e.byteOffset > 0 else { return nil }
        let snap = TailCursorSnapshot(
            inode: e.stamp.inode,
            device: e.stamp.device,
            byteOffset: e.byteOffset,
            boundary: e.boundary
        )
        return (snap, e.state)
    }

    func seedCheckpoint(_ path: String, cursor: TailCursorSnapshot, state: State) {
        guard files[path] == nil, cursor.byteOffset > 0 else { return }
        let syntheticStamp = FileStamp(
            inode: cursor.inode,
            size: cursor.byteOffset,
            device: cursor.device,
            changed: timespec(tv_sec: 0, tv_nsec: 0),
            seconds: 0,
            nanos: 0,
            type: S_IFREG
        )
        files[path] = Entry(
            state: state,
            stamp: syntheticStamp,
            byteOffset: cursor.byteOffset,
            boundary: cursor.boundary,
            partialBoundary: Data()
        )
    }

    func read(
        _ path: String,
        stamp precomputedStamp: FileStamp? = nil,
        initial: (Date) -> State,
        shouldConsumeFullLine: ((Data, inout State, Date) -> Bool)? = nil,
        consume: (inout State, Data, Date) -> Void
    ) throws -> State {
        let stamp = try precomputedStamp ?? FileStamp(path)
        guard stamp.type == S_IFREG else { throw CocoaError(.fileReadUnknown) }
        if let old = files[path], old.stamp == stamp { return old.state }

        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0, info.st_ino == stamp.inode else {
            throw CocoaError(.fileReadUnknown)
        }
        func boundary(at offset: UInt64) throws -> Data {
            let length = Int(min(offset, 64))
            if length == 0 { return Data() }
            try handle.seek(toOffset: offset - UInt64(length))
            guard let bytes = try handle.read(upToCount: length), bytes.count == length else {
                throw CocoaError(.fileReadUnknown)
            }
            return bytes
        }

        var entry = files[path]
        if let old = entry, old.stamp.inode == stamp.inode, old.stamp.device == stamp.device, stamp.size >= old.stamp.size {
            let matches = try boundary(at: old.byteOffset) == old.boundary
            if !matches { entry = nil }
            else if old.byteOffset < old.stamp.size, !old.partialBoundary.isEmpty, try boundary(at: old.stamp.size) != old.partialBoundary { entry = nil }
        } else { entry = nil }
        var next = entry ?? Entry(state: initial(stamp.modified), stamp: stamp,
                                  byteOffset: 0, boundary: Data(), partialBoundary: Data())

        let initialCursor = entry?.stamp.size ?? 0
        var cursor = initialCursor
        try handle.seek(toOffset: cursor)
        let modified = stamp.modified
        let headerCap = Self.headerGateBytes
        var pendingHeader = Data()
        if shouldConsumeFullLine != nil && cursor < stamp.size {
            pendingHeader.reserveCapacity(headerCap)
        }

        do {
            while cursor < stamp.size {
                try autoreleasepool {
                    let count = Int(min(256 * 1024, stamp.size - cursor))
                    guard let chunk = try handle.read(upToCount: count), !chunk.isEmpty else {
                        throw CocoaError(.fileReadUnknown)
                    }
                    var start = chunk.startIndex
                    while let newline = chunk[start...].firstIndex(of: 10) {
                        if next.byteOffset < initialCursor {
                            try handle.seek(toOffset: next.byteOffset)
                            let length = Int(cursor - next.byteOffset)
                            guard var line = try handle.read(upToCount: length), line.count == length else {
                                throw CocoaError(.fileReadUnknown)
                            }
                            line.append(chunk[start..<newline])
                            for part in line.split(separator: 10) {
                                if let gate = shouldConsumeFullLine {
                                    if gate(part.prefix(headerCap), &next.state, modified) {
                                        consume(&next.state, part, modified)
                                    }
                                } else {
                                    consume(&next.state, part, modified)
                                }
                            }
                            try handle.seek(toOffset: cursor + UInt64(chunk.count))
                            pendingHeader.removeAll(keepingCapacity: true)
                        } else if next.byteOffset < cursor {
                            if let gate = shouldConsumeFullLine {
                                if pendingHeader.count < headerCap && start < newline {
                                    let needed = min(headerCap - pendingHeader.count, newline - start)
                                    pendingHeader.append(chunk[start..<(start + needed)])
                                }
                                let needFull = gate(pendingHeader, &next.state, modified)
                                pendingHeader.removeAll(keepingCapacity: true)
                                if needFull {
                                    try handle.seek(toOffset: next.byteOffset)
                                    let length = Int(cursor - next.byteOffset)
                                    guard var line = try handle.read(upToCount: length), line.count == length else {
                                        throw CocoaError(.fileReadUnknown)
                                    }
                                    line.append(chunk[start..<newline])
                                    consume(&next.state, line, modified)
                                    try handle.seek(toOffset: cursor + UInt64(chunk.count))
                                }
                            } else {
                                try handle.seek(toOffset: next.byteOffset)
                                let length = Int(cursor - next.byteOffset)
                                guard var line = try handle.read(upToCount: length), line.count == length else {
                                    throw CocoaError(.fileReadUnknown)
                                }
                                line.append(chunk[start..<newline])
                                consume(&next.state, line, modified)
                                try handle.seek(toOffset: cursor + UInt64(chunk.count))
                            }
                        } else if start < newline {
                            let slice = chunk[start..<newline]
                            if let gate = shouldConsumeFullLine {
                                if gate(slice.prefix(headerCap), &next.state, modified) {
                                    consume(&next.state, slice, modified)
                                }
                            } else {
                                consume(&next.state, slice, modified)
                            }
                        }
                        start = newline + 1
                        next.byteOffset = cursor + UInt64(start - chunk.startIndex)
                    }

                    if shouldConsumeFullLine != nil,
                       next.byteOffset >= initialCursor,
                       start < chunk.endIndex,
                       pendingHeader.count < headerCap {
                        let needed = min(headerCap - pendingHeader.count, chunk.endIndex - start)
                        pendingHeader.append(chunk[start..<(start + needed)])
                    }
                    cursor += UInt64(chunk.count)
                }
            }
            if next.byteOffset != entry?.byteOffset { next.boundary = try boundary(at: next.byteOffset) }
            next.partialBoundary = next.byteOffset < stamp.size ? try boundary(at: stamp.size) : Data()
        } catch {
            files.removeValue(forKey: path)
            throw error
        }
        next.stamp = stamp
        files[path] = next
        return next.state
    }
}

// MARK: - Persistent Binary Cold-File Cache (Single Contiguous Buffer + Zero-Copy Coalesced Batch)

struct SettledLogMeta {
    var stamp: FileStamp
    var latestModel: String
    var totalTokens: Int
    var latestTPS: Double?
    var lastStepAt: Date
    var projectID: UInt32
    var rowOffset: Int
    var recordCount: Int
}

final class LocalColdFileCache {
    private static let magic: UInt64 = 0x504C5343_56303031 // "PLSCV001"
    private let cacheURL: URL
    private var entries: [String: SettledLogMeta] = [:]
    private var flatRows: [RequestRecord] = []
    private var isLoaded = false
    private var isDirty = false
    private(set) var areRowsEvicted = false
    private var coalescedRevision = UUID()
    private var totalCachedRecordCount: Int = 0

    init(cacheURL: URL) {
        self.cacheURL = cacheURL
    }

    convenience init(name: String) {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches", isDirectory: true)
        self.init(cacheURL: base
            .appendingPathComponent("Pulse", isDirectory: true)
            .appendingPathComponent("collectors", isDirectory: true)
            .appendingPathComponent("\(name)_v1.bin"))
    }

    var hasResidentRows: Bool {
        isLoaded && !areRowsEvicted && !flatRows.isEmpty
    }

    func loadIfNeeded() {
        guard !isLoaded else { return }
        isLoaded = true
        guard let data = try? Data(contentsOf: cacheURL, options: .mappedIfSafe),
              let decoded = Self.decode(data) else {
            return
        }
        entries = decoded.entries
        flatRows = decoded.flatRows
        areRowsEvicted = false
        totalCachedRecordCount = decoded.flatRows.count
    }

    private func recomputeTotalCount() {
        totalCachedRecordCount = entries.values.reduce(0) { $0 + $1.recordCount }
    }

    private func rotateRevision() {
        coalescedRevision = UUID()
        recomputeTotalCount()
    }

    private func compactExcluding(_ excluded: Set<String>) {
        guard !excluded.isEmpty else { return }
        var nextEntries: [String: SettledLogMeta] = [:]
        nextEntries.reserveCapacity(max(0, entries.count - excluded.count))
        var nextRows: [RequestRecord] = []
        let keptCount = entries.reduce(0) { acc, kv in
            excluded.contains(kv.key) ? acc : (acc + kv.value.recordCount)
        }
        nextRows.reserveCapacity(max(0, keptCount))

        for (path, var meta) in entries where !excluded.contains(path) {
            let newOffset = nextRows.count
            if meta.recordCount > 0 {
                let end = min(flatRows.count, meta.rowOffset + meta.recordCount)
                if meta.rowOffset >= 0 && meta.rowOffset < end {
                    nextRows.append(contentsOf: flatRows[meta.rowOffset..<end])
                }
            }
            meta.rowOffset = newOffset
            meta.recordCount = nextRows.count - newOffset
            nextEntries[path] = meta
        }
        entries = nextEntries
        flatRows = nextRows
    }

    func lookup(_ path: String, stamp: FileStamp) -> SettledLogMeta? {
        loadIfNeeded()
        guard let hit = entries[path], hit.stamp == stamp else { return nil }
        return hit
    }

    func storeEntry(
        _ path: String,
        stamp: FileStamp,
        latestModel: String,
        totalTokens: Int,
        latestTPS: Double?,
        lastStepAt: Date,
        project: Project,
        rows: [RequestRecord],
        markDirty: Bool = true
    ) {
        loadIfNeeded()
        guard !areRowsEvicted || hydrateRowsIfNeeded() else { return }
        if entries[path] != nil {
            compactExcluding([path])
        }
        let offset = flatRows.count
        if !rows.isEmpty {
            flatRows.append(contentsOf: rows)
        }
        entries[path] = SettledLogMeta(
            stamp: stamp,
            latestModel: latestModel,
            totalTokens: totalTokens,
            latestTPS: latestTPS,
            lastStepAt: lastStepAt,
            projectID: AIInternPool.shared.internProject(project),
            rowOffset: offset,
            recordCount: rows.count
        )
        rotateRevision()
        if markDirty { isDirty = true }
    }

    func updateProjectIfNeeded(path: String, project: Project) {
        loadIfNeeded()
        let targetID = AIInternPool.shared.internProject(project)
        guard let existing = entries[path], existing.projectID != targetID else { return }
        guard !areRowsEvicted || hydrateRowsIfNeeded() else { return }
        guard var meta = entries[path] else { return }
        meta.projectID = targetID
        entries[path] = meta
        if meta.recordCount > 0 {
            let end = min(flatRows.count, meta.rowOffset + meta.recordCount)
            if meta.rowOffset >= 0 && meta.rowOffset < end {
                for idx in meta.rowOffset..<end {
                    flatRows[idx].projectID = targetID
                }
            }
        }
        rotateRevision()
        isDirty = true
    }

    func remove(_ path: String) {
        guard entries[path] != nil else { return }
        guard !areRowsEvicted || hydrateRowsIfNeeded() else { return }
        compactExcluding([path])
        rotateRevision()
        isDirty = true
    }

    func coalescedBatch() -> RecordBatch? {
        loadIfNeeded()
        guard totalCachedRecordCount > 0 else { return nil }
        if areRowsEvicted {
            return RecordBatch(revision: coalescedRevision, records: [], isDeferredColdPlaceholder: true)
        }
        return RecordBatch(revision: coalescedRevision, records: flatRows, isDeferredColdPlaceholder: false)
    }

    func evictRowsForIdle() {
        guard isLoaded, !areRowsEvicted else { return }
        flushToDiskIfDirty()
        guard !isDirty else { return }
        flatRows.removeAll(keepingCapacity: false)
        areRowsEvicted = true
    }

    @discardableResult
    func hydrateRowsIfNeeded() -> Bool {
        loadIfNeeded()
        guard areRowsEvicted else { return false }
        guard let data = try? Data(contentsOf: cacheURL, options: .mappedIfSafe),
              var decoded = Self.decode(data),
              decoded.flatRows.count == totalCachedRecordCount else { return false }
        for (path, var loaded) in decoded.entries {
            if let current = entries[path], current.stamp == loaded.stamp, loaded.projectID != current.projectID {
                if loaded.recordCount > 0 {
                    let end = min(decoded.flatRows.count, loaded.rowOffset + loaded.recordCount)
                    if loaded.rowOffset >= 0 && loaded.rowOffset < end {
                        for idx in loaded.rowOffset..<end {
                            decoded.flatRows[idx].projectID = current.projectID
                        }
                    }
                }
                loaded.projectID = current.projectID
                decoded.entries[path] = loaded
                isDirty = true
            }
        }
        entries = decoded.entries
        flatRows = decoded.flatRows
        areRowsEvicted = false
        recomputeTotalCount()
        return true
    }

    private func flushToDiskIfDirty() {
        guard isDirty, !areRowsEvicted else { return }
        let encoded = Self.encode(entries, flatRows: flatRows)
        let dir = cacheURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try encoded.write(to: cacheURL, options: .atomic)
            isDirty = false
        } catch {
            // Keep the only complete copy resident and retry on the next flush.
            return
        }
    }

    func pruneAndFlush(seen: Set<String>) {
        loadIfNeeded()
        let stale = Set(entries.keys.filter { !seen.contains($0) })
        if !stale.isEmpty {
            guard !areRowsEvicted || hydrateRowsIfNeeded() else { return }
            compactExcluding(stale)
            rotateRevision()
            isDirty = true
        }
        flushToDiskIfDirty()
    }

    // MARK: - Compact Unaligned Binary Codec

    fileprivate static func providerTag(_ p: AIProvider) -> UInt8 {
        switch p {
        case .gpt: return 0
        case .gemini: return 1
        case .claude: return 2
        }
    }

    fileprivate static func providerFromTag(_ t: UInt8) -> AIProvider? {
        switch t {
        case 0: return .gpt
        case 1: return .gemini
        case 2: return .claude
        default: return nil
        }
    }

    private static func encode(_ map: [String: SettledLogMeta], flatRows: [RequestRecord]) -> Data {
        let pool = AIInternPool.shared
        var stringList: [String] = []
        var stringToIdx: [String: UInt32] = [:]

        func internStr(_ s: String) -> UInt32 {
            if let idx = stringToIdx[s] { return idx }
            let idx = UInt32(stringList.count)
            stringList.append(s)
            stringToIdx[s] = idx
            return idx
        }

        func internOptStr(_ s: String?) -> UInt32 {
            guard let s else { return UInt32.max }
            return internStr(s)
        }

        var modelIDToStrIdx: [UInt32: UInt32] = [:]
        var projIDToStrPair: [UInt32: (UInt32, UInt32)] = [:]

        for (_, entry) in map {
            _ = internStr(entry.latestModel)
            if projIDToStrPair[entry.projectID] == nil {
                let p = pool.project(for: entry.projectID)
                projIDToStrPair[entry.projectID] = (internOptStr(p.projectPath), internOptStr(p.customName))
            }
            let end = min(flatRows.count, entry.rowOffset + entry.recordCount)
            if entry.rowOffset >= 0 && entry.rowOffset < end {
                for idx in entry.rowOffset..<end {
                    let r = flatRows[idx]
                    if modelIDToStrIdx[r.modelID] == nil {
                        modelIDToStrIdx[r.modelID] = internStr(pool.model(for: r.modelID))
                    }
                    if projIDToStrPair[r.projectID] == nil {
                        let p = pool.project(for: r.projectID)
                        projIDToStrPair[r.projectID] = (internOptStr(p.projectPath), internOptStr(p.customName))
                    }
                }
            }
        }

        var out = Data()
        out.reserveCapacity(64 + stringList.count * 24 + map.count * 96 + flatRows.count * 48)

        func put<T>(_ value: T) {
            var v = value
            withUnsafeBytes(of: &v) { out.append(contentsOf: $0) }
        }

        func putString(_ s: String) {
            let utf8 = s.utf8
            put(UInt32(utf8.count).littleEndian)
            out.append(contentsOf: utf8)
        }

        put(magic.littleEndian)
        put(UInt32(stringList.count).littleEndian)
        for s in stringList {
            putString(s)
        }

        put(UInt32(map.count).littleEndian)
        for (path, entry) in map {
            putString(path)
            let st = entry.stamp
            put(st.inode.littleEndian)
            put(st.size.littleEndian)
            put(Int32(st.device).littleEndian)
            put(UInt16(st.type).littleEndian)
            put(Int64(st.seconds).littleEndian)
            put(Int64(st.nanos).littleEndian)
            put(Int64(st.changed.tv_sec).littleEndian)
            put(Int64(st.changed.tv_nsec).littleEndian)

            put(internStr(entry.latestModel).littleEndian)
            put(Int64(entry.totalTokens).littleEndian)
            let lTps: Float = entry.latestTPS.map(Float.init) ?? -1
            put(lTps.bitPattern.littleEndian)
            put(entry.lastStepAt.timeIntervalSince1970.bitPattern.littleEndian)

            let pair = projIDToStrPair[entry.projectID] ?? (UInt32.max, UInt32.max)
            put(pair.0.littleEndian)
            put(pair.1.littleEndian)

            let end = min(flatRows.count, entry.rowOffset + entry.recordCount)
            let validStart = (entry.rowOffset >= 0 && entry.rowOffset <= end) ? entry.rowOffset : end
            let validCount = end - validStart
            put(UInt32(validCount).littleEndian)
            for idx in validStart..<end {
                let r = flatRows[idx]
                put(providerTag(r.provider))
                let mIdx = modelIDToStrIdx[r.modelID] ?? 0
                put(mIdx.littleEndian)
                put(r.timestampEpoch.bitPattern.littleEndian)
                put(Int64(r.inputTokens).littleEndian)
                put(Int64(r.cachedTokens).littleEndian)
                put(Int64(r.outputTokens).littleEndian)
                put(r.rawTPS.bitPattern.littleEndian)
                let rPair = projIDToStrPair[r.projectID] ?? pair
                put(rPair.0.littleEndian)
                put(rPair.1.littleEndian)
            }
        }
        return out
    }

    private static func decode(_ data: Data) -> (entries: [String: SettledLogMeta], flatRows: [RequestRecord])? {
        var offset = 0
        let count = data.count

        func readU8() -> UInt8? {
            guard offset + 1 <= count else { return nil }
            defer { offset += 1 }
            return data[data.startIndex + offset]
        }

        func readU16() -> UInt16? {
            guard offset + 2 <= count else { return nil }
            var v: UInt16 = 0
            _ = withUnsafeMutableBytes(of: &v) { data.copyBytes(to: $0, from: (data.startIndex + offset)..<(data.startIndex + offset + 2)) }
            offset += 2
            return UInt16(littleEndian: v)
        }

        func readU32() -> UInt32? {
            guard offset + 4 <= count else { return nil }
            var v: UInt32 = 0
            _ = withUnsafeMutableBytes(of: &v) { data.copyBytes(to: $0, from: (data.startIndex + offset)..<(data.startIndex + offset + 4)) }
            offset += 4
            return UInt32(littleEndian: v)
        }

        func readI32() -> Int32? {
            readU32().map { Int32(bitPattern: $0) }
        }

        func readU64() -> UInt64? {
            guard offset + 8 <= count else { return nil }
            var v: UInt64 = 0
            _ = withUnsafeMutableBytes(of: &v) { data.copyBytes(to: $0, from: (data.startIndex + offset)..<(data.startIndex + offset + 8)) }
            offset += 8
            return UInt64(littleEndian: v)
        }

        func readI64() -> Int64? {
            readU64().map { Int64(bitPattern: $0) }
        }

        func readString() -> String? {
            guard let len32 = readU32() else { return nil }
            let len = Int(len32)
            guard len >= 0, offset + len <= count else { return nil }
            let slice = data[(data.startIndex + offset)..<(data.startIndex + offset + len)]
            offset += len
            return String(data: slice, encoding: .utf8)
        }

        guard readU64() == magic,
              let strCount32 = readU32(), strCount32 <= 200_000 else { return nil }
        let strCount = Int(strCount32)
        var strings: [String] = []
        strings.reserveCapacity(strCount)
        for _ in 0..<strCount {
            guard let s = readString() else { return nil }
            strings.append(s)
        }

        let pool = AIInternPool.shared
        var strIdxToModelID = [UInt32?](repeating: nil, count: strCount)
        func modelID(for idx: UInt32) -> UInt32? {
            let i = Int(idx)
            guard i >= 0, i < strCount else { return nil }
            if let existing = strIdxToModelID[i] { return existing }
            let id = pool.internModel(strings[i])
            strIdxToModelID[i] = id
            return id
        }

        var pairToProjID: [UInt64: UInt32] = [:]
        func projectID(pathIdx: UInt32, customIdx: UInt32) -> UInt32? {
            let pStr: String?
            if pathIdx == UInt32.max {
                pStr = nil
            } else {
                guard Int(pathIdx) < strCount else { return nil }
                pStr = strings[Int(pathIdx)]
            }
            let cStr: String?
            if customIdx == UInt32.max {
                cStr = nil
            } else {
                guard Int(customIdx) < strCount else { return nil }
                cStr = strings[Int(customIdx)]
            }
            let key = (UInt64(pathIdx) << 32) | UInt64(customIdx)
            if let cached = pairToProjID[key] { return cached }
            let id = pool.internProject(Project(projectPath: pStr, customName: cStr))
            pairToProjID[key] = id
            return id
        }

        guard let fileCount32 = readU32(), fileCount32 <= 200_000 else { return nil }
        var result: [String: SettledLogMeta] = [:]
        result.reserveCapacity(Int(fileCount32))
        var flatRows: [RequestRecord] = []
        let estRows = max(64, (count - offset) / 48)
        flatRows.reserveCapacity(estRows)

        for _ in 0..<Int(fileCount32) {
            guard let path = readString(),
                  let inode = readU64(),
                  let size = readU64(),
                  let dev = readI32(),
                  let mode = readU16(),
                  let mSec = readI64(),
                  let mNsec = readI64(),
                  let cSec = readI64(),
                  let cNsec = readI64(),
                  let latestModelIdx = readU32(), Int(latestModelIdx) < strCount,
                  let totalTok = readI64(),
                  let latestTpsBits = readU32(),
                  let lastStepBits = readU64(),
                  let projPathIdx = readU32(),
                  let projCustomIdx = readU32(),
                  let entryProjID = projectID(pathIdx: projPathIdx, customIdx: projCustomIdx),
                  let recCount32 = readU32(), recCount32 <= 2_000_000 else { return nil }

            let stamp = FileStamp(
                inode: inode,
                size: size,
                device: dev_t(dev),
                changed: timespec(tv_sec: Int(cSec), tv_nsec: Int(cNsec)),
                seconds: Int(mSec),
                nanos: Int(mNsec),
                type: mode_t(mode)
            )
            let lTpsFloat = Float(bitPattern: latestTpsBits)
            let latestTPS: Double? = lTpsFloat >= 0 ? Double(lTpsFloat) : nil
            let lastStepAt = Date(timeIntervalSince1970: Double(bitPattern: lastStepBits))

            let recCount = Int(recCount32)
            let rowStart = flatRows.count
            for _ in 0..<recCount {
                guard let pTag = readU8(),
                      let prov = providerFromTag(pTag),
                      let mIdx = readU32(),
                      let mID = modelID(for: mIdx),
                      let tsBits = readU64(),
                      let inp = readI64(),
                      let cached = readI64(),
                      let out = readI64(),
                      let tpsBits = readU32(),
                      let rProjPathIdx = readU32(),
                      let rProjCustomIdx = readU32(),
                      let rProjID = projectID(pathIdx: rProjPathIdx, customIdx: rProjCustomIdx) else { return nil }

                flatRows.append(RequestRecord(
                    provider: prov,
                    modelID: mID,
                    timestampEpoch: Double(bitPattern: tsBits),
                    inputTokens: Int(inp),
                    cachedTokens: Int(cached),
                    outputTokens: Int(out),
                    tpsRaw: Float(bitPattern: tpsBits),
                    hostID: 0,
                    projectID: rProjID
                ))
            }

            result[path] = SettledLogMeta(
                stamp: stamp,
                latestModel: strings[Int(latestModelIdx)],
                totalTokens: Int(totalTok),
                latestTPS: latestTPS,
                lastStepAt: lastStepAt,
                projectID: entryProjID,
                rowOffset: rowStart,
                recordCount: recCount
            )
        }
        return (result, flatRows)
    }
}

// MARK: - Active Large-File Tail Checkpoint Cache (Skips Re-Reading 400MB+ Active Sessions on Restart)

struct ActiveCodexCheckpoint {
    var cursor: TailCursorSnapshot
    var foundSessionMeta: Bool
    var sessionId: String
    var currentModel: String
    var lastRawCwd: String
    var project: Project
    var isRunning: Bool
    var updatedAtEpoch: Double
    var latestTPS: Double?
    var totalTokens: Int
    var line: Int
    var turnTimings: [String: Double]
    var turnIndices: [String: [Int]]
    var rows: [RequestRecord]
}

final class ActiveCodexCheckpointCache {
    private static let magic: UInt64 = 0x504C5341_43445831 // "PLSACDX1"
    private static let minCheckpointBytes: UInt64 = 1_048_576 // 1 MB
    private let cacheURL: URL
    private var entries: [String: ActiveCodexCheckpoint] = [:]
    private var lastFlushedOffsets: [String: UInt64] = [:]
    private var isLoaded = false
    private var isDirty = false

    init() {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches", isDirectory: true)
        self.cacheURL = base
            .appendingPathComponent("Pulse", isDirectory: true)
            .appendingPathComponent("collectors", isDirectory: true)
            .appendingPathComponent("codex_active_v1.bin")
    }

    func loadIfNeeded() {
        guard !isLoaded else { return }
        isLoaded = true
        guard let data = try? Data(contentsOf: cacheURL, options: .mappedIfSafe),
              let decoded = Self.decode(data) else { return }
        entries = decoded
        for (path, cp) in decoded {
            lastFlushedOffsets[path] = cp.cursor.byteOffset
        }
    }

    func checkpoint(for path: String) -> ActiveCodexCheckpoint? {
        loadIfNeeded()
        return entries[path]
    }

    func recordIfAdvanced(path: String, make: () -> ActiveCodexCheckpoint?) {
        loadIfNeeded()
        guard let cp = make(), cp.cursor.byteOffset >= Self.minCheckpointBytes else { return }
        let prev = lastFlushedOffsets[path] ?? 0
        if prev == 0 || cp.cursor.byteOffset >= prev + Self.minCheckpointBytes {
            entries[path] = cp
            lastFlushedOffsets[path] = cp.cursor.byteOffset
            isDirty = true
        }
    }

    func remove(_ path: String) {
        if entries.removeValue(forKey: path) != nil {
            lastFlushedOffsets.removeValue(forKey: path)
            isDirty = true
        }
    }

    func pruneAndFlush(activePaths: Set<String>) {
        loadIfNeeded()
        if !entries.keys.allSatisfy(activePaths.contains) {
            entries = entries.filter { activePaths.contains($0.key) }
            lastFlushedOffsets = lastFlushedOffsets.filter { activePaths.contains($0.key) }
            isDirty = true
        }
        guard isDirty else { return }
        isDirty = false
        let dir = cacheURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoded = Self.encode(entries)
        try? encoded.write(to: cacheURL, options: .atomic)
    }

    private static func encode(_ map: [String: ActiveCodexCheckpoint]) -> Data {
        let pool = AIInternPool.shared
        var out = Data()
        out.reserveCapacity(128 + map.count * 256)

        func put<T>(_ value: T) {
            var v = value
            withUnsafeBytes(of: &v) { out.append(contentsOf: $0) }
        }
        func putData(_ d: Data) {
            put(UInt32(d.count).littleEndian)
            out.append(d)
        }
        func putString(_ s: String) {
            let utf8 = s.utf8
            put(UInt32(utf8.count).littleEndian)
            out.append(contentsOf: utf8)
        }
        func putOptString(_ s: String?) {
            if let s {
                put(UInt8(1))
                putString(s)
            } else {
                put(UInt8(0))
            }
        }

        put(magic.littleEndian)
        put(UInt32(map.count).littleEndian)
        for (path, cp) in map {
            putString(path)
            put(cp.cursor.inode.littleEndian)
            put(Int32(cp.cursor.device).littleEndian)
            put(cp.cursor.byteOffset.littleEndian)
            putData(cp.cursor.boundary)

            put(UInt8(cp.foundSessionMeta ? 1 : 0))
            putString(cp.sessionId)
            putString(cp.currentModel)
            putString(cp.lastRawCwd)
            putOptString(cp.project.projectPath)
            putOptString(cp.project.customName)
            put(UInt8(cp.isRunning ? 1 : 0))
            put(cp.updatedAtEpoch.bitPattern.littleEndian)
            let lTps: Float = cp.latestTPS.map(Float.init) ?? -1
            put(lTps.bitPattern.littleEndian)
            put(Int64(cp.totalTokens).littleEndian)
            put(Int64(cp.line).littleEndian)

            put(UInt32(cp.turnTimings.count).littleEndian)
            for (k, v) in cp.turnTimings {
                putString(k)
                put(v.bitPattern.littleEndian)
            }
            put(UInt32(cp.turnIndices.count).littleEndian)
            for (k, arr) in cp.turnIndices {
                putString(k)
                put(UInt32(arr.count).littleEndian)
                for idx in arr { put(Int32(clamping: idx).littleEndian) }
            }

            put(UInt32(cp.rows.count).littleEndian)
            for r in cp.rows {
                put(LocalColdFileCache.providerTag(r.provider))
                putString(pool.model(for: r.modelID))
                put(r.timestampEpoch.bitPattern.littleEndian)
                put(Int64(r.inputTokens).littleEndian)
                put(Int64(r.cachedTokens).littleEndian)
                put(Int64(r.outputTokens).littleEndian)
                put(r.rawTPS.bitPattern.littleEndian)
                let rp = pool.project(for: r.projectID)
                putOptString(rp.projectPath)
                putOptString(rp.customName)
            }
        }
        return out
    }

    private static func decode(_ data: Data) -> [String: ActiveCodexCheckpoint]? {
        var offset = 0
        let count = data.count
        let pool = AIInternPool.shared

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
        func readBytes() -> Data? {
            guard let len32 = readU32() else { return nil }
            let len = Int(len32)
            guard len >= 0, offset + len <= count else { return nil }
            let slice = Data(data[(data.startIndex + offset)..<(data.startIndex + offset + len)])
            offset += len
            return slice
        }
        func readString() -> String? {
            readBytes().flatMap { String(data: $0, encoding: .utf8) }
        }
        func readOptString() -> (ok: Bool, val: String?) {
            guard let flag = readU8() else { return (false, nil) }
            if flag == 0 { return (true, nil) }
            guard let s = readString() else { return (false, nil) }
            return (true, s)
        }

        guard readU64() == magic,
              let fileCount32 = readU32(), fileCount32 <= 1024 else { return nil }
        var result: [String: ActiveCodexCheckpoint] = [:]
        for _ in 0..<Int(fileCount32) {
            guard let path = readString(),
                  let inode = readU64(),
                  let dev = readI32(),
                  let byteOffset = readU64(),
                  let boundary = readBytes(),
                  let foundMetaFlag = readU8(),
                  let sessionId = readString(),
                  let currentModel = readString(),
                  let lastRawCwd = readString() else { return nil }
            let pPath = readOptString()
            let pCustom = readOptString()
            guard pPath.ok, pCustom.ok,
                  let runFlag = readU8(),
                  let updatedBits = readU64(),
                  let lTpsBits = readU32(),
                  let totalTok = readI64(),
                  let lineNum = readI64(),
                  let timingCnt = readU32(), timingCnt <= 256 else { return nil }

            var timings: [String: Double] = [:]
            for _ in 0..<Int(timingCnt) {
                guard let k = readString(), let vBits = readU64() else { return nil }
                timings[k] = Double(bitPattern: vBits)
            }
            guard let indicesCnt = readU32(), indicesCnt <= 256 else { return nil }
            var indices: [String: [Int]] = [:]
            for _ in 0..<Int(indicesCnt) {
                guard let k = readString(), let arrCnt = readU32(), arrCnt <= 100_000 else { return nil }
                var arr: [Int] = []
                arr.reserveCapacity(Int(arrCnt))
                for _ in 0..<Int(arrCnt) {
                    guard let idx = readI32() else { return nil }
                    arr.append(Int(idx))
                }
                indices[k] = arr
            }

            guard let recCnt = readU32(), recCnt <= 2_000_000 else { return nil }
            var rows: [RequestRecord] = []
            rows.reserveCapacity(Int(recCnt))
            for _ in 0..<Int(recCnt) {
                guard let pTag = readU8(),
                      let prov = LocalColdFileCache.providerFromTag(pTag),
                      let mStr = readString(),
                      let tsBits = readU64(),
                      let inp = readI64(),
                      let cached = readI64(),
                      let out = readI64(),
                      let tpsBits = readU32() else { return nil }
                let rpPath = readOptString()
                let rpCustom = readOptString()
                guard rpPath.ok, rpCustom.ok else { return nil }
                let rProjID = pool.internProject(Project(projectPath: rpPath.val, customName: rpCustom.val))
                rows.append(RequestRecord(
                    provider: prov,
                    modelID: pool.internModel(mStr),
                    timestampEpoch: Double(bitPattern: tsBits),
                    inputTokens: Int(inp),
                    cachedTokens: Int(cached),
                    outputTokens: Int(out),
                    tpsRaw: Float(bitPattern: tpsBits),
                    hostID: 0,
                    projectID: rProjID
                ))
            }

            let lTpsF = Float(bitPattern: lTpsBits)
            result[path] = ActiveCodexCheckpoint(
                cursor: TailCursorSnapshot(inode: inode, device: dev_t(dev), byteOffset: byteOffset, boundary: boundary),
                foundSessionMeta: foundMetaFlag != 0,
                sessionId: sessionId,
                currentModel: currentModel,
                lastRawCwd: lastRawCwd,
                project: Project(projectPath: pPath.val, customName: pCustom.val),
                isRunning: runFlag != 0,
                updatedAtEpoch: Double(bitPattern: updatedBits),
                latestTPS: lTpsF >= 0 ? Double(lTpsF) : nil,
                totalTokens: Int(totalTok),
                line: Int(lineNum),
                turnTimings: timings,
                turnIndices: indices,
                rows: rows
            )
        }
        return result
    }
}
