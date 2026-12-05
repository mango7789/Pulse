import Foundation
import Darwin

struct Project: Equatable, Sendable {
    let cwd: String?
    let projectPath: String?
    let customName: String?
    var projectName: String {
        if let customName, !customName.isEmpty { return customName }
        return projectPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "未归属"
    }

    init(cwd: String?, projectPath: String?, customName: String? = nil) {
        self.cwd = cwd
        self.projectPath = projectPath
        self.customName = customName
    }

    static let unknown = Project(cwd: nil, projectPath: nil)

    static func resolve(_ raw: String?) -> Project {
        guard let raw else { return .unknown }
        let path = raw.hasPrefix("file:") ? URL(string: raw)?.path : raw
        guard let path, path.hasPrefix("/") else { return .unknown }
        let cwd = URL(fileURLWithPath: path).standardizedFileURL.path
        var dir = URL(fileURLWithPath: cwd).resolvingSymlinksInPath()
        while dir.path != "/" && !dir.path.isEmpty {
            if FileManager.default.fileExists(atPath: dir.appendingPathComponent(".git").path) {
                return Project(cwd: cwd, projectPath: dir.path)
            }
            dir.deleteLastPathComponent()
        }
        return Project(cwd: cwd, projectPath: cwd)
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
struct FileStamp: Equatable {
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

/// The cursor commits only through a newline. A short boundary fingerprint detects
/// truncate-and-regrow between polls even when the writer reuses the inode.
final class JSONLTails<State> {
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
    func cached(_ path: String) -> State? { files[path]?.state }

    func read(_ path: String, initial: (Date) -> State,
              consume: (inout State, Data, Date) -> Void) throws -> State {
        let stamp = try FileStamp(path)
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
        if let old = entry, old.stamp.inode == stamp.inode, old.stamp.device == stamp.device, stamp.size > old.stamp.size {
            let matches = try boundary(at: old.byteOffset) == old.boundary
            if !matches { entry = nil }
            else if old.byteOffset < old.stamp.size, try boundary(at: old.stamp.size) != old.partialBoundary { entry = nil }
        } else { entry = nil }
        var next = entry ?? Entry(state: initial(stamp.modified), stamp: stamp,
                                  byteOffset: 0, boundary: Data(), partialBoundary: Data())
        // An unfinished line can grow across many polls. Scan only newly arrived bytes.
        // Fetch its prefix once, when the terminating newline actually arrives.
        var cursor = entry?.stamp.size ?? 0
        try handle.seek(toOffset: cursor)
        let modified = stamp.modified
        do {
            while cursor < stamp.size {
                try autoreleasepool {
                    let count = Int(min(256 * 1024, stamp.size - cursor))
                    guard let chunk = try handle.read(upToCount: count), !chunk.isEmpty else {
                        throw CocoaError(.fileReadUnknown)
                    }
                    var start = chunk.startIndex
                    while let newline = chunk[start...].firstIndex(of: 10) {
                        if next.byteOffset < cursor {
                            try handle.seek(toOffset: next.byteOffset)
                            let length = Int(cursor - next.byteOffset)
                            guard var line = try handle.read(upToCount: length), line.count == length else {
                                throw CocoaError(.fileReadUnknown)
                            }
                            line.append(chunk[start..<newline])
                            // A writer can rewrite an unfinished line before appending.
                            for part in line.split(separator: 10) { consume(&next.state, part, modified) }
                            try handle.seek(toOffset: cursor + UInt64(chunk.count))
                        } else if start < newline {
                            consume(&next.state, chunk[start..<newline], modified)
                        }
                        start = newline + 1
                        next.byteOffset = cursor + UInt64(start - chunk.startIndex)
                    }
                    cursor += UInt64(chunk.count)
                }
            }
            if next.byteOffset != entry?.byteOffset { next.boundary = try boundary(at: next.byteOffset) }
            next.partialBoundary = next.byteOffset < stamp.size ? try boundary(at: stamp.size) : Data()
        } catch {
            // State can be a reference type already advanced by consume. Force a clean retry.
            files.removeValue(forKey: path)
            throw error
        }
        next.stamp = stamp
        files[path] = next
        return next.state
    }
}
