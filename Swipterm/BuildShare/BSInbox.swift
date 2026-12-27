#if SIDELOAD && !JAILBREAK
import Foundation
import Darwin

nonisolated struct BSItem: Sendable {
    let claimed: Bool
    let cancelled: Bool
    let receipt: BSReceipt?
}

nonisolated enum BSInboxError: String, Error, Sendable {
    case badRoot = "bad_root", wrongPair = "wrong_pair", badID = "bad_id"
    case badRequest = "bad_request", badCancel = "bad_cancel", badReceipt = "bad_receipt"
    case notDirectory = "not_directory", notRegular = "not_regular", badSize = "bad_size"
    case tooMany = "use_explicit_id", io = "io_error"
    case alreadyClaimed = "already_claimed", notClaimed = "not_claimed"
    case unownedReceipt = "unowned_receipt", conflict = "conflicting_receipt"
    case readback = "readback_failed"
}

// Synchronous. Only the serialized BSStore calls here while holding scope and file coordination.
nonisolated enum BSInbox {
    private static let limit = 8192
    private static let directory = O_RDONLY | O_DIRECTORY | O_CLOEXEC

    static func pair(at root: URL) throws -> String {
        try withSpace(root, expected: nil) { _, marker in marker }
    }

    static func ids(at root: URL, pair: String) throws -> [String] {
        try withSpace(root, expected: pair) { space, _ in
            let copy = Darwin.dup(space)
            guard copy >= 0 else { throw BSInboxError.io }
            guard let stream = Darwin.fdopendir(copy) else {
                Darwin.close(copy)
                throw BSInboxError.io
            }
            defer { Darwin.closedir(stream) }
            var count = 0
            var result: [String] = []
            while true {
                errno = 0
                guard let entry = Darwin.readdir(stream) else {
                    guard errno == 0 else { throw BSInboxError.io }
                    break
                }
                let length = Int(entry.pointee.d_namlen)
                let id = withUnsafeBytes(of: &entry.pointee.d_name) {
                    String(decoding: $0.prefix(length), as: UTF8.self)
                }
                if id == "." || id == ".." { continue }
                count += 1
                guard count <= 129 else { throw BSInboxError.tooMany }
                guard valid(id) else { continue }
                let job = try child(space, id)
                defer { Darwin.close(job) }
                // A directory alone (including a .pending-* write) is not a request.
                if try read(job, "request.json") == request(pair, id) {
                    result.append(id)
                }
            }
            return result.sorted()
        }
    }

    static func inspect(at root: URL, pair: String, id: String) throws -> BSItem {
        try withJob(root, pair, id) { job in
            try BSItem(claimed: claimed(job), cancelled: cancelled(job, pair, id),
                       receipt: status(job, pair, id))
        }
    }

    static func claim(at root: URL, pair: String, id: String) throws -> Bool {
        try withJob(root, pair, id) { job in
            guard try !claimed(job) else { throw BSInboxError.alreadyClaimed }
            guard try status(job, pair, id) == nil else { throw BSInboxError.unownedReceipt }
            let pending = try cancelled(job, pair, id)
            guard Darwin.mkdirat(job, "claimed", 0o700) == 0 else {
                throw errno == EEXIST ? BSInboxError.alreadyClaimed : BSInboxError.io
            }
            // Permanent fence: even an uncertain sync must never roll back a claim.
            guard Darwin.fsync(job) == 0 else { throw BSInboxError.io }
            return pending
        }
    }

    static func publish(_ receipt: BSReceipt, at root: URL) throws {
        let pair = receipt.pair, id = receipt.id
        try withJob(root, pair, id) { job in
            guard try needsWrite(job, receipt) else { return }
            guard let raw = try? receipt.encoded(), (1...limit).contains(raw.count),
                  try decode(raw, pair, id) == receipt else { throw BSInboxError.badReceipt }
            let tmp = ".pending-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            let flags = O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC
            let fd = Darwin.openat(job, tmp, flags, mode_t(0o600))
            guard fd >= 0 else { throw BSInboxError.io }
            var renamed = false
            defer { if !renamed { Darwin.unlinkat(job, tmp, 0) } }
            try writeAndClose(fd, raw)
            guard try read(job, tmp) == raw else { throw BSInboxError.readback }
            // Recheck after the potentially slow write, before replacing anything.
            try verify(job, pair, id)
            guard try needsWrite(job, receipt) else { return }
            guard Darwin.renameat(job, tmp, job, "status.json") == 0 else { throw BSInboxError.io }
            renamed = true
            guard Darwin.fsync(job) == 0 else { throw BSInboxError.io }
            guard try read(job, "status.json") == raw else { throw BSInboxError.readback }
        }
    }

    private static func valid(_ value: String) -> Bool {
        value.utf8.count == 32 && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    private static func request(_ pair: String, _ id: String, cancel: Bool = false) -> Data {
        let field = cancel ? "\"cancel\":true," : ""
        return Data("{\(field)\"id\":\"\(id)\",\"pair\":\"\(pair)\",\"task\":\"check\",\"v\":1}\n".utf8)
    }

    private static func verify(_ job: Int32, _ pair: String, _ id: String) throws {
        guard try read(job, "request.json") == request(pair, id) else { throw BSInboxError.badRequest }
    }

    private static func cancelled(_ job: Int32, _ pair: String, _ id: String) throws -> Bool {
        guard let raw = try read(job, "cancel.json") else { return false }
        guard raw == request(pair, id, cancel: true) else { throw BSInboxError.badCancel }
        return true
    }

    private static func claimed(_ job: Int32) throws -> Bool {
        guard let info = try metadata(job, "claimed") else { return false }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw BSInboxError.notDirectory }
        return true
    }

    private static func decode(_ raw: Data, _ pair: String, _ id: String) throws -> BSReceipt {
        guard raw.last == 10, raw.allSatisfy({ $0 < 128 }),
              let value = try? BSReceipt.parse(raw, pair: pair, id: id),
              value.pair == pair, value.id == id, (try? value.encoded()) == raw else {
            throw BSInboxError.badReceipt
        }
        return value
    }

    private static func status(_ job: Int32, _ pair: String, _ id: String) throws -> BSReceipt? {
        guard let raw = try read(job, "status.json") else { return nil }
        return try decode(raw, pair, id)
    }

    private static func needsWrite(_ job: Int32, _ receipt: BSReceipt) throws -> Bool {
        guard try claimed(job) else { throw BSInboxError.notClaimed }
        guard let old = try status(job, receipt.pair, receipt.id) else { return true }
        if old == receipt { return false }
        guard !old.isFinal else { throw BSInboxError.conflict }
        return true
    }

    private static func withJob<T>(_ root: URL, _ pair: String, _ id: String,
                                   _ body: (Int32) throws -> T) throws -> T {
        guard valid(id) else { throw BSInboxError.badID }
        return try withSpace(root, expected: pair) { space, _ in
            let job = try child(space, id)
            defer { Darwin.close(job) }
            try verify(job, pair, id)
            return try body(job)
        }
    }

    private static func withSpace<T>(_ root: URL, expected: String?,
                                     _ body: (Int32, String) throws -> T) throws -> T {
        if let expected, !valid(expected) { throw BSInboxError.badID }
        guard root.isFileURL, (root.host ?? "").isEmpty || root.host == "localhost",
              root.path.hasPrefix("/"), !root.path.utf8.contains(0), !root.absoluteString.contains("%00"),
              !root.pathComponents.contains("..") else { throw BSInboxError.badRoot }
        // Open the scoped URL in one syscall: no read permission needed on ancestors.
        // The system may spell the sandbox prefix with the /var alias. Normalize
        // only that OS-defined prefix, never resolve user-controlled symlinks.
        let canonical = root.path.hasPrefix("/var/")
            ? URL(fileURLWithPath: "/private" + root.path, isDirectory: true) : root
        let top = canonical.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, directory | O_NOFOLLOW_ANY)
        }
        guard top >= 0 else { throw BSInboxError.badRoot }
        defer { Darwin.close(top) }
        let space = try child(top, "BuildShare-v1")
        defer { Darwin.close(space) }
        let prefix = "{\"pair\":\""
        guard let raw = try read(space, "pair.json") else { throw BSInboxError.wrongPair }
        let pair = String(decoding: raw.dropFirst(prefix.utf8.count).prefix(32), as: UTF8.self)
        guard valid(pair), raw == Data("\(prefix)\(pair)\",\"v\":1}\n".utf8),
              expected == nil || expected == pair else { throw BSInboxError.wrongPair }
        return try body(space, pair)
    }

    private static func child(_ parent: Int32, _ name: String) throws -> Int32 {
        let fd = Darwin.openat(parent, name, directory | O_NOFOLLOW)
        guard fd >= 0 else { throw BSInboxError.notDirectory }
        return fd
    }

    private static func metadata(_ parent: Int32, _ name: String) throws -> stat? {
        var info = stat()
        if Darwin.fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return info }
        guard errno == ENOENT else { throw BSInboxError.io }
        return nil
    }

    // Only initial ENOENT means absent. Never turn a failed or short read into nil.
    private static func read(_ parent: Int32, _ name: String) throws -> Data? {
        guard let before = try metadata(parent, name) else { return nil }
        guard before.st_mode & S_IFMT == S_IFREG, before.st_nlink == 1 else {
            throw BSInboxError.notRegular
        }
        let flags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        let fd = Darwin.openat(parent, name, flags)
        guard fd >= 0 else { throw BSInboxError.io }
        defer { Darwin.close(fd) }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0 else { throw BSInboxError.io }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            throw BSInboxError.notRegular
        }
        guard info.st_size > 0, info.st_size <= limit else { throw BSInboxError.badSize }
        let size = Int(info.st_size)
        var bytes = Data(count: size + 1)
        try bytes.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            var offset = 0
            while offset < buffer.count {
                let n = Darwin.read(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if n < 0 && errno == EINTR { continue }
                guard n >= 0 else { throw BSInboxError.io }
                if n == 0 { break }
                offset += n
            }
            guard offset == size else { throw BSInboxError.io }
        }
        bytes.removeLast()
        return bytes
    }

    private static func writeAndClose(_ fd: Int32, _ raw: Data) throws {
        do {
            try raw.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
                var offset = 0
                while offset < buffer.count {
                    let n = Darwin.write(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                    if n < 0 && errno == EINTR { continue }
                    guard n > 0 else { throw BSInboxError.io }
                    offset += n
                }
            }
            guard Darwin.fsync(fd) == 0 else { throw BSInboxError.io }
        } catch {
            Darwin.close(fd)
            throw error
        }
        guard Darwin.close(fd) == 0 else { throw BSInboxError.io }
    }
}
#endif
