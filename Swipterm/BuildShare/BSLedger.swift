#if SIDELOAD && !JAILBREAK
import Foundation
import Darwin

/// The coordinator serializes all access and calls reconcile only with no live worker.
nonisolated struct BSLedger: Sendable {
    private nonisolated enum Fault: Error {
        case badKey, bindingMismatch, storage, badRecord, badTransition
        case missingPrivate, missingClaim, conflict, readbackFailed
    }

    private let folder: String
    private let header: Data

    init(directory: URL, containerID: String, user: String) throws {
        guard directory.isFileURL, !directory.path.isEmpty, !directory.path.utf8.contains(0) else {
            throw Fault.storage
        }
        guard !containerID.isEmpty, !user.isEmpty else { throw Fault.bindingMismatch }
        folder = directory.path + "/Ledger"
        // One versioned, unambiguous binding line followed by the original wire bytes.
        // Binding is deliberately not part of the lookup key.
        let c = Data(containerID.utf8).base64EncodedString()
        let u = Data(user.utf8).base64EncodedString()
        header = Data("BSL1:\(c):\(u)\n".utf8)
        guard mkdir(folder, 0o700) == 0 || errno == EEXIST else { throw Fault.storage }
        try checkFolder()
    }

    private func checkFolder() throws {
        var info = stat()
        guard lstat(folder, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o700 else { throw Fault.storage }
    }

    private func path(pair: String, id: String) throws -> String {
        func valid(_ s: String) -> Bool {
            s.utf8.count == 32 && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        guard valid(pair), valid(id) else { throw Fault.badKey }
        return "\(folder)/\(pair)-\(id).receipt"
    }

    private func decode(_ body: Data, pair: String, id: String) throws -> BSReceipt {
        guard let value = try? BSReceipt.parse(body, pair: pair, id: id),
              value.pair == pair, value.id == id, value.isFinal || value.state == "running" else {
            throw Fault.badRecord
        }
        return value
    }

    func read(pair: String, id: String) throws -> BSReceipt? {
        let name = try path(pair: pair, id: id)
        try checkFolder()
        let fd = Darwin.open(name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            guard errno == ENOENT else { throw Fault.storage }
            try checkFolder() // A missing ledger directory is not a new job.
            return nil
        }
        defer { _ = Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o600,
              info.st_size > header.count, info.st_size <= header.count + 8192 else { throw Fault.badRecord }
        let size = Int(info.st_size)
        var raw = Data(count: size + 1)
        let count = raw.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            guard let base = bytes.baseAddress else { return -1 }
            return Darwin.read(fd, base, bytes.count)
        }
        guard count == size else { throw Fault.storage }
        guard raw.starts(with: header) else { throw Fault.bindingMismatch }
        return try decode(raw.subdata(in: header.count..<size), pair: pair, id: id)
    }

    func save(_ receipt: BSReceipt) throws {
        let pair = receipt.pair, id = receipt.id
        let name = try path(pair: pair, id: id)
        if let old = try read(pair: pair, id: id) {
            guard old.state == "running" else { throw Fault.badTransition }
        } else {
            guard receipt.state == "running" || receipt.state == "cancelled" else { throw Fault.badTransition }
        }
        guard let body = try? receipt.encoded(), (1...8192).contains(body.count),
              try decode(body, pair: pair, id: id) == receipt else { throw Fault.badRecord }
        try replace(name, with: header + body)
        guard try read(pair: pair, id: id) == receipt else { throw Fault.readbackFailed }
    }

    private func replace(_ name: String, with raw: Data) throws {
        let temp = "\(folder)/.\(UUID().uuidString).tmp"
        let fd = Darwin.open(temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Fault.storage }
        let count = raw.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            guard let base = bytes.baseAddress else { return -1 }
            return Darwin.write(fd, base, bytes.count)
        }
        let flushed = count == raw.count && fsync(fd) == 0
        let closed = Darwin.close(fd) == 0
        guard flushed, closed, rename(temp, name) == 0 else {
            _ = unlink(temp)
            throw Fault.storage
        }
    }

    /// nil authorizes a fresh claim, never a retry. The caller publishes non-nil results.
    func reconcile(pair: String, id: String, claimed: Bool, visible: BSReceipt?) throws -> BSReceipt? {
        guard let local = try read(pair: pair, id: id) else {
            guard !claimed, visible == nil else { throw Fault.missingPrivate }
            return nil
        }
        if let visible {
            guard visible.pair == pair, visible.id == id,
                  visible.state == "running" || visible == local else { throw Fault.conflict }
        }
        if local.isFinal { return local }
        guard claimed else { throw Fault.missingClaim }
        let stopped = local.interrupted()
        guard stopped.pair == pair, stopped.id == id, stopped.state == "interrupted" else { throw Fault.badRecord }
        try save(stopped)
        return stopped
    }
}
#endif
