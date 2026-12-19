import CoreServices
import Foundation

enum LocalSource: CaseIterable, Sendable { case codex, antigravity, claude }

struct WatcherChangeSet: Sendable {
    var sources = Set<LocalSource>()
    var fullScanSources = Set<LocalSource>()
    var changedPaths: [LocalSource: Set<String>] = [:]

    var isEmpty: Bool { sources.isEmpty }

    static var allFullScan: WatcherChangeSet {
        let all = Set(LocalSource.allCases)
        return WatcherChangeSet(sources: all, fullScanSources: all, changedPaths: [:])
    }

    mutating func addPath(_ path: String, for source: LocalSource, requiresFullScan: Bool) {
        sources.insert(source)
        if requiresFullScan {
            fullScanSources.insert(source)
        } else if !fullScanSources.contains(source) {
            changedPaths[source, default: []].insert(path)
        }
    }

    mutating func merge(_ other: WatcherChangeSet) {
        sources.formUnion(other.sources)
        fullScanSources.formUnion(other.fullScanSources)
        for (src, paths) in other.changedPaths where !fullScanSources.contains(src) {
            changedPaths[src, default: []].formUnion(paths)
        }
        for src in fullScanSources {
            changedPaths.removeValue(forKey: src)
        }
    }

    func specificPaths(for source: LocalSource) -> Set<String>? {
        if fullScanSources.contains(source) { return nil }
        guard let paths = changedPaths[source], !paths.isEmpty else { return nil }
        return paths
    }
}

@MainActor
final class DirectoryWatcher {
    private var stream: FSEventStreamRef?
    private var pending: DispatchWorkItem?
    private var dirty = WatcherChangeSet()
    private let refresh: @MainActor (WatcherChangeSet) -> Void
    init(refresh: @escaping @MainActor (WatcherChangeSet) -> Void) { self.refresh = refresh }

    func start() {
        stop()
        let home = NSHomeDirectory()
        let fm = FileManager.default
        let candidateRoots = [
            home + "/.codex",
            home + "/.claude/projects",
            home + "/.gemini",
            home + "/.t3/userdata/providers/antigravity"
        ]
        let watched = candidateRoots.filter { fm.fileExists(atPath: $0) }
        guard !watched.isEmpty else { return }

        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let flags = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer
        stream = FSEventStreamCreate(
            nil,
            directoryWatcherFSEventsCallback,
            &context,
            watched as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            1.0,
            UInt32(flags)
        )
        if let stream {
            FSEventStreamSetDispatchQueue(stream, .main)
            FSEventStreamStart(stream)
        }
    }

    fileprivate func schedule(_ incoming: WatcherChangeSet) {
        dirty.merge(incoming)
        guard pending == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            pending = nil
            let changes = dirty
            dirty = WatcherChangeSet()
            refresh(changes)
        }
        pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: item)
    }

    func stop() {
        pending?.cancel()
        pending = nil
        dirty = WatcherChangeSet()
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
        }
    }
}

private let directoryWatcherFSEventsCallback: FSEventStreamCallback = { _, info, count, rawPaths, flags, _ in
    guard let info else { return }
    let rawAddr = Int(bitPattern: info)
    let paths = unsafeBitCast(rawPaths, to: NSArray.self) as? [String] ?? []
    let structuralMask = UInt32(
        kFSEventStreamEventFlagItemCreated
        | kFSEventStreamEventFlagItemRemoved
        | kFSEventStreamEventFlagItemRenamed
    )
    let rescanMask = UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged)

    var changes = WatcherChangeSet()
    for i in 0..<count {
        let evFlags = flags[i]
        if (evFlags & rescanMask) != 0 {
            changes = .allFullScan
            break
        }
        guard i < paths.count else { continue }
        let path = paths[i]
        let isStructural = (evFlags & structuralMask) != 0

        if path.contains("/.gemini/") || path.contains("/.t3/userdata/providers/antigravity/") {
            if path.hasSuffix("/transcript.jsonl") {
                changes.addPath(path, for: .antigravity, requiresFullScan: isStructural)
            } else if path.hasSuffix("/conversation_summaries.db")
                || path.hasSuffix("/conversation_summaries.db-wal")
                || (path.hasSuffix(".json") && path.contains("/config/projects/")) {
                changes.addPath(path, for: .antigravity, requiresFullScan: true)
            }
        } else if path.contains("/.codex/") {
            if path.contains("/sessions/") && path.hasSuffix(".jsonl") {
                changes.addPath(path, for: .codex, requiresFullScan: isStructural)
            } else if path.hasSuffix("/state_5.sqlite") || path.hasSuffix("/state_5.sqlite-wal") {
                changes.addPath(path, for: .codex, requiresFullScan: true)
            }
        } else if path.contains("/.claude/") && path.hasSuffix(".jsonl") {
            changes.addPath(path, for: .claude, requiresFullScan: isStructural)
        }
    }
    guard !changes.isEmpty else { return }
    MainActor.assumeIsolated {
        guard let ptr = UnsafeMutableRawPointer(bitPattern: rawAddr) else { return }
        Unmanaged<DirectoryWatcher>.fromOpaque(ptr).takeUnretainedValue().schedule(changes)
    }
}
