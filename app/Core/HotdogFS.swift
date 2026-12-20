//
//  HotdogFS.swift
//  HotCards
//
//  File operations on paths outside the app sandbox, on top of the sandbox
//  extensions HotdogAccess consumes. Every operation makes sure a grant covers
//  its path first: the deepest existing path that can be granted, walking up to
//  /private/var/mobile. A grant is kept for the lifetime of the process.
//

import Foundation

enum HotdogError: LocalizedError {
    case unsupportedPath(String)
    case grantFailed(path: String, detail: String)
    case io(path: String, operation: String, code: Int32, message: String)

    var errorDescription: String? {
        switch self {
        case .unsupportedPath(let path):
            return localized("%@ is outside the roots hotd0g reaches.", path)
        case .grantFailed(let path, let detail):
            return localized("No access to %@: %@", path, detail)
        case .io(let path, let operation, let code, let message):
            return localized("%@ %@ failed: %@ (errno %lld)", operation, path, message, Int(code))
        }
    }

    /// Whether the failure was a permission decision, which a grant on the
    /// path's own directory can still resolve.
    var isPermissionDenied: Bool {
        if case .io(_, _, let code, _) = self { return code == EACCES || code == EPERM }
        return false
    }
}

struct HotdogEntry: Hashable {
    let name: String
    let path: String
    let isDirectory: Bool
    let isSymbolicLink: Bool
    let size: UInt64
}

final class HotdogFS {

    static let shared = HotdogFS()

    /// The roots hotd0g reaches, in canonical form.
    static let mobileRoot = "/private/var/mobile"
    static let containersRoot = "/private/var/mobile/Containers"
    static let mediaRoot = "/private/var/mobile/Media"
    static let libraryRoot = "/private/var/mobile/Library"

    private let lock = NSLock()
    private var grantedRoots: Set<String> = []

    private init() {}

    // MARK: - Access

    static func canonical(_ path: String) -> String {
        var p = (path as NSString).standardizingPath
        if p.hasPrefix("/var/") { p = "/private" + p }
        return p
    }

    static func supports(_ path: String) -> Bool {
        HDSupportsPath(canonical(path))
    }

    /// Whether a live grant already covers `path`.
    func isCovered(_ path: String) -> Bool {
        let target = Self.canonical(path)
        lock.lock()
        defer { lock.unlock() }
        return grantedRoots.contains { target == $0 || target.hasPrefix($0 + "/") }
    }

    /// Makes sure a grant covers `path` and returns the granted root.
    @discardableResult
    func ensureAccess(_ path: String) throws -> String {
        let target = Self.canonical(path)
        if !Self.supports(target) { throw HotdogError.unsupportedPath(target) }
        if isCovered(target) { return target }

        var candidate = target
        var detail = HDStatus()
        while candidate.hasPrefix(Self.mobileRoot) {
            var error: NSString?
            if pathExists(candidate) {
                let handle = HDGrant(candidate, &error)
                if handle >= 0 {
                    lock.lock()
                    grantedRoots.insert(candidate)
                    lock.unlock()
                    return candidate
                }
                detail = (error as String?) ?? HDStatus()
            }
            if candidate == Self.mobileRoot { break }
            let parent = (candidate as NSString).deletingLastPathComponent
            if parent == candidate || !parent.hasPrefix(Self.mobileRoot) { break }
            candidate = parent
        }
        throw HotdogError.grantFailed(path: target, detail: detail)
    }

    /// Grants exactly `path`, bypassing the ancestor search. Used when a grant
    /// on an ancestor did not reach the path an operation failed on.
    private func grantExactly(_ path: String) throws {
        let target = Self.canonical(path)
        var error: NSString?
        let handle = HDGrant(target, &error)
        guard handle >= 0 else {
            throw HotdogError.grantFailed(path: target, detail: (error as String?) ?? HDStatus())
        }
        lock.lock()
        grantedRoots.insert(target)
        lock.unlock()
    }

    /// Runs `body` with access to `path`. When the operation is refused although
    /// an ancestor is granted, the path's own directory is granted and the
    /// operation is tried once more.
    private func withAccess<T>(_ path: String, operation: String, _ body: () throws -> T) throws -> T {
        try ensureAccess(path)
        do {
            return try body()
        } catch let error as HotdogError where error.isPermissionDenied {
            let parent = (Self.canonical(path) as NSString).deletingLastPathComponent
            guard Self.supports(parent), !isCovered(parent) else { throw error }
            try grantExactly(parent)
            do {
                return try body()
            } catch let retry as HotdogError {
                throw HotdogError.io(path: Self.canonical(path), operation: operation,
                                     code: retry.isPermissionDenied ? EACCES : 0,
                                     message: localized("%@; a grant on %@ did not help", retry.localizedDescription, parent))
            }
        }
    }

    // MARK: - Queries

    func pathExists(_ path: String) -> Bool {
        var st = stat()
        return lstat(Self.canonical(path), &st) == 0
    }

    func isDirectory(_ path: String) -> Bool {
        var st = stat()
        guard lstat(Self.canonical(path), &st) == 0 else { return false }
        if (st.st_mode & S_IFMT) == S_IFLNK {
            return stat(Self.canonical(path), &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
        }
        return (st.st_mode & S_IFMT) == S_IFDIR
    }

    func isReadable(_ path: String) -> Bool {
        access(Self.canonical(path), R_OK) == 0
    }

    func isWritable(_ path: String) -> Bool {
        access(Self.canonical(path), W_OK) == 0
    }

    func fileSize(_ path: String) -> UInt64 {
        var st = stat()
        guard lstat(Self.canonical(path), &st) == 0 else { return 0 }
        return UInt64(st.st_size)
    }

    /// The children of a directory, directories first, then by name.
    func list(_ path: String) throws -> [HotdogEntry] {
        let dir = Self.canonical(path)
        return try withAccess(dir, operation: localized("listing")) {
            let names: [String]
            do {
                names = try FileManager.default.contentsOfDirectory(atPath: dir)
            } catch {
                throw Self.posixError(error, path: dir, operation: "listing")
            }
            let entries = names.map { name -> HotdogEntry in
                let child = (dir as NSString).appendingPathComponent(name)
                var st = stat()
                let ok = lstat(child, &st) == 0
                let link = ok && (st.st_mode & S_IFMT) == S_IFLNK
                var directory = ok && (st.st_mode & S_IFMT) == S_IFDIR
                if link { directory = isDirectory(child) }
                return HotdogEntry(name: name, path: child, isDirectory: directory,
                                   isSymbolicLink: link, size: ok ? UInt64(st.st_size) : 0)
            }
            return entries.sorted {
                if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        }
    }

    // MARK: - Reading and writing

    func read(_ path: String) throws -> Data {
        let file = Self.canonical(path)
        return try withAccess(file, operation: localized("reading")) {
            do {
                return try Data(contentsOf: URL(fileURLWithPath: file))
            } catch {
                throw Self.posixError(error, path: file, operation: "reading")
            }
        }
    }

    /// Writes `data` in place: an existing file keeps its inode, owner and
    /// flags; a new file is created with mode 0644.
    func write(_ path: String, data: Data) throws {
        let file = Self.canonical(path)
        try withAccess(file, operation: localized("writing")) {
            let fd = open(file, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o644)
            guard fd >= 0 else {
                throw HotdogError.io(path: file, operation: "writing", code: errno,
                                     message: String(cString: strerror(errno)))
            }
            var written = 0
            let result: Int32 = data.withUnsafeBytes { raw -> Int32 in
                guard let base = raw.baseAddress else { return 0 }
                while written < data.count {
                    let n = Darwin.write(fd, base.advanced(by: written), data.count - written)
                    if n < 0 {
                        if errno == EINTR { continue }
                        return -1
                    }
                    written += n
                }
                return 0
            }
            let failure = result != 0 ? errno : 0
            close(fd)
            guard result == 0 else {
                throw HotdogError.io(path: file, operation: "writing", code: failure,
                                     message: String(cString: strerror(failure)))
            }
            // System daemons read these files while the device is locked, so
            // they must not be readable only after the first unlock of a boot.
            try? FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: file)
        }
    }

    func createDirectory(_ path: String) throws {
        let dir = Self.canonical(path)
        try withAccess(dir, operation: localized("creating")) {
            do {
                try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            } catch {
                throw Self.posixError(error, path: dir, operation: "creating")
            }
        }
    }

    func remove(_ path: String) throws {
        let target = Self.canonical(path)
        try withAccess(target, operation: localized("removing")) {
            do {
                try FileManager.default.removeItem(atPath: target)
            } catch {
                throw Self.posixError(error, path: target, operation: "removing")
            }
        }
    }

    /// Copies a local file or directory tree to `destination`, replacing what
    /// is already there. Intermediate directories of the destination are created.
    /// - Parameter isSkipped: names left out at every level of the tree.
    func copyTree(from source: URL, to destination: String, skipping isSkipped: (String) -> Bool = { _ in false }) throws {
        let target = Self.canonical(destination)
        try createDirectory(target)
        try withAccess(target, operation: localized("copying into")) {
            try Self.copyTreeContents(from: source, to: target, skipping: isSkipped)
        }
    }

    /// Copies a file, or the contents of a directory tree, into the existing
    /// directory `target`, replacing what is already there.
    static func copyTreeContents(from source: URL, to target: String, skipping isSkipped: (String) -> Bool) throws {
        let manager = FileManager.default
        var isDir: ObjCBool = false
        guard manager.fileExists(atPath: source.path, isDirectory: &isDir) else {
            throw HotdogError.io(path: source.path, operation: localized("copying from"), code: ENOENT,
                                 message: localized("source does not exist"))
        }
        let items: [String]
        do {
            items = isDir.boolValue ? try manager.contentsOfDirectory(atPath: source.path) : [source.lastPathComponent]
        } catch {
            throw Self.posixError(error, path: source.path, operation: localized("copying from"))
        }
        for item in items where !isSkipped(item) {
            let from = isDir.boolValue ? source.appendingPathComponent(item) : source
            let to = (target as NSString).appendingPathComponent(item)
            var status = stat()
            if lstat(to, &status) == 0 {
                do {
                    try manager.removeItem(atPath: to)
                } catch {
                    throw Self.posixError(error, path: to, operation: localized("replacing"))
                }
            }
            let type = (try? manager.attributesOfItem(atPath: from.path)[.type]) as? FileAttributeType
            if isDir.boolValue && type == .typeDirectory {
                do {
                    try manager.createDirectory(atPath: to, withIntermediateDirectories: true)
                } catch {
                    throw Self.posixError(error, path: to, operation: localized("creating"))
                }
                try copyTreeContents(from: from, to: to, skipping: isSkipped)
            } else {
                do {
                    try manager.copyItem(atPath: from.path, toPath: to)
                } catch {
                    throw Self.posixError(error, path: to, operation: localized("copying"))
                }
            }
        }
    }

    // MARK: - Errors

    private static func posixError(_ error: Error, path: String, operation: String) -> HotdogError {
        let ns = error as NSError
        let code: Int32
        if ns.domain == NSPOSIXErrorDomain {
            code = Int32(ns.code)
        } else if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError,
                  underlying.domain == NSPOSIXErrorDomain {
            code = Int32(underlying.code)
        } else {
            code = 0
        }
        return HotdogError.io(path: path, operation: operation, code: code,
                              message: ns.localizedDescription)
    }
}
