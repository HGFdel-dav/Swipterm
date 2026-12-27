#if SIDELOAD && !JAILBREAK
import Foundation

// A bookmark belongs to this app. Never convert a path supplied by the sender
// into an authorization. Binding a folder alone does NOT enable execution.
nonisolated struct BSBinding: Codable, Equatable, Sendable {
    let containerID: String
    let user: String
    let pair: String
    let bookmark: Data
    var enabled: Bool
}

// One private executor; all accesses are short synchronous operations. No
// file presenter, shared-file lock, or coordination spans a guest operation.
actor BSStore {
    private func directory() throws -> URL {
        let fm = FileManager.default
        let support = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                 appropriateFor: nil, create: true)
        let root = support.appendingPathComponent("BuildShare75", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        return root
    }

    private func configURL() throws -> URL {
        try directory().appendingPathComponent("connection.plist")
    }

    func load() throws -> BSBinding? {
        let path = try configURL()
        let bytes: Data
        do { bytes = try Data(contentsOf: path) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        let saved = try PropertyListDecoder().decode(BSBinding.self, from: bytes)
        guard BSReceipt.token(saved.pair), !saved.containerID.isEmpty,
              !saved.user.isEmpty, saved.user != "root", saved.user != "0",
              !saved.bookmark.isEmpty else { throw BSFault.binding }
        return saved
    }

    private func persist(_ binding: BSBinding) throws {
        let encoded = try PropertyListEncoder().encode(binding)
        try encoded.write(to: configURL(), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        guard try load() == binding else { throw BSFault.storage }
    }

    private func access<T>(_ url: URL, writing: Bool, _ body: (URL) throws -> T) throws -> T {
        guard url.isFileURL, url.lastPathComponent == "BuildShare" else { throw BSFault.folder }
        guard url.startAccessingSecurityScopedResource() else { throw BSFault.expired }
        defer { url.stopAccessingSecurityScopedResource() }
        let details = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isUbiquitousItemKey])
        guard details.isDirectory == true, details.isSymbolicLink != true,
              details.isUbiquitousItem != true else { throw BSFault.folder }
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var error: NSError?
        var output: Result<T, any Error>?
        func visit(_ coordinated: URL) {
            output = Result { try body(coordinated) }
        }
        if writing {
            coordinator.coordinate(writingItemAt: url, options: [], error: &error, byAccessor: visit)
        } else {
            coordinator.coordinate(readingItemAt: url, options: .withoutChanges, error: &error, byAccessor: visit)
        }
        if let error { throw error }
        guard let output else { throw BSFault.folder }
        return try output.get()
    }

    private func folder<T>(_ binding: BSBinding, writing: Bool = false,
                           _ body: (URL) throws -> T) throws -> T {
        var stale = false
        let url = try URL(resolvingBookmarkData: binding.bookmark, options: [.withoutUI],
                          relativeTo: nil, bookmarkDataIsStale: &stale)
        guard !stale else { throw BSFault.expired }
        return try access(url, writing: writing) { root in
            guard try BSInbox.pair(at: root) == binding.pair else { throw BSFault.changed }
            return try body(root)
        }
    }

    func bind(_ url: URL, containerID: String, user: String) throws -> BSBinding {
        let binding = try access(url, writing: false) { root in
            let pair = try BSInbox.pair(at: root)
            let mark = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
            return BSBinding(containerID: containerID, user: user, pair: pair, bookmark: mark, enabled: false)
        }
        try folder(binding) { _ in () }
        try persist(binding)
        return binding
    }

    func setEnabled(_ enabled: Bool, for binding: BSBinding) throws -> BSBinding {
        if enabled {
            guard try load() == binding else { throw BSFault.changed }
            try folder(binding) { _ in () }
        }
        var updated = binding
        updated.enabled = enabled
        try persist(updated)
        return updated
    }

    func forget() throws {
        let path = try configURL()
        do { try FileManager.default.removeItem(at: path) }
        catch let error as CocoaError where error.code == .fileNoSuchFile { }
        guard try load() == nil else { throw BSFault.storage }
    }

    private func ledger(_ binding: BSBinding) throws -> BSLedger {
        try BSLedger(directory: directory(), containerID: binding.containerID, user: binding.user)
    }

    // Called only by the single coordinator, and never while a previous check is alive.
    // Read-only scans never replace a completed result, nor write to an idle folder.
    func take(_ binding: BSBinding) throws -> BSReceipt? {
        guard binding.enabled, try load() == binding else { throw BSFault.changed }
        let book = try ledger(binding)
        let pair = binding.pair
        let action: (String, BSReceipt?)? = try folder(binding) { root in
            for id in try BSInbox.ids(at: root, pair: pair) {
                try Task.checkCancellation()
                let item = try BSInbox.inspect(at: root, pair: pair, id: id)
                let saved = try book.reconcile(pair: pair, id: id, claimed: item.claimed, visible: item.receipt)
                if saved == nil || saved != item.receipt { return (id, saved) }
            }
            return nil
        }
        guard let (id, prior) = action else { return nil }
        try Task.checkCancellation()
        if let prior {
            try folder(binding, writing: true) { try BSInbox.publish(prior, at: $0) }
            return prior
        }
        return try folder(binding, writing: true) { root in
            try Task.checkCancellation()
            let cancelled = try BSInbox.claim(at: root, pair: pair, id: id)
            let step = cancelled ? "cancelled_before_start" : "accepted"
            let initial = BSReceipt(pair: pair, id: id, state: cancelled ? "cancelled" : "running",
                                    step: step, log: [step], code: cancelled ? 130 : nil, data: [:])
            try book.save(initial)
            try BSInbox.publish(initial, at: root)
            return initial
        }
    }

    func begin(_ binding: BSBinding, accepted: BSReceipt) throws -> BSReceipt {
        guard binding.enabled, try load() == binding,
              accepted.pair == binding.pair, accepted.state == "running", accepted.step == "accepted" else {
            throw BSFault.changed
        }
        let book = try ledger(binding)
        guard try book.read(pair: binding.pair, id: accepted.id) == accepted else { throw BSFault.conflict }
        return try folder(binding, writing: true) { root in
            let item = try BSInbox.inspect(at: root, pair: binding.pair, id: accepted.id)
            guard item.claimed, item.receipt == accepted else { throw BSFault.conflict }
            let next = item.cancelled ? accepted.next("cancelled", "cancelled_before_start", 130)
                : accepted.next("running", "check", nil)
            try book.save(next)
            try BSInbox.publish(next, at: root)
            return next
        }
    }

    func cancellationRequested(_ binding: BSBinding, running: BSReceipt) throws -> Bool {
        try folder(binding) { root in
            let item = try BSInbox.inspect(at: root, pair: binding.pair, id: running.id)
            guard item.claimed, item.receipt == running else { throw BSFault.conflict }
            return item.cancelled
        }
    }

    func finish(_ binding: BSBinding, result: BSReceipt) throws {
        guard result.isFinal, result.pair == binding.pair else { throw BSFault.conflict }
        // Even a provider failure at the end must not lose our result.
        try ledger(binding).save(result)
        try folder(binding, writing: true) { try BSInbox.publish(result, at: $0) }
    }
}
#endif
