#if SIDELOAD && !JAILBREAK
import Darwin
import Foundation
import SwiptermKit

@MainActor
enum BSProbe {
    private nonisolated enum Failure: Error {
        case binding, distribution, account, pipe, execution, output
    }

    static func run(
        system: ContainerSystem, store: ContainerStore, containerID: String, user: String
    ) async throws -> [String: BSValue] {
        try Task.checkCancellation()
        guard !containerID.isEmpty, user != "root", Container.isValidUsername(user),
              let runtime = system.runtime?.linux else { throw Failure.binding }

        @MainActor func validateBinding() throws {
            guard system.state == .running, system.runtime?.linux === runtime, store.runtime === runtime,
                  store.activeContainerID == containerID, let container = store.activeContainer,
                  container.id == containerID, container.metadata.setupCompleted,
                  container.metadata.linux?.distribution == .ubuntu,
                  container.metadata.defaultUser == user else { throw Failure.binding }
        }

        try validateBinding()
        let fs = runtime.fileSystem
        let release = try await fs.contents(of: "/etc/os-release")
        guard release.count <= 16384, let text = String(data: release, encoding: .utf8),
              !text.utf8.contains(0), OSRelease(text).distribution == .ubuntu else { throw Failure.distribution }
        try Task.checkCancellation()
        try validateBinding()
        guard try await fs.stat("/etc/passwd") == .regular else { throw Failure.account }
        try Task.checkCancellation()
        try validateBinding()
        let uid = try accountUID(try await fs.contents(of: "/etc/passwd"), user: user)
        try validateBinding()
        try Task.checkCancellation()
        let result = try await check(runtime: runtime, user: user, uid: uid)
        try validateBinding()
        return result
    }

    private static func accountUID(_ data: Data, user: String) throws -> UInt32 {
        guard data.count <= 262144, !data.contains(0), !data.contains(13),
              let text = String(data: data, encoding: .utf8) else { throw Failure.account }
        var uid: UInt32?
        for line in text.split(separator: "\n") {
            let fields = line.split(separator: ":", omittingEmptySubsequences: false)
            guard let name = fields.first, name == user else { continue }
            guard uid == nil, fields.count == 7, let value = UInt32(fields[2]),
                  value > 0, value < UInt32.max, fields[2] == String(value),
                  ["/bin/bash", "/usr/bin/bash", "/bin/sh", "/usr/bin/sh", "/bin/dash", "/usr/bin/dash"]
                    .contains(String(fields[6])) else { throw Failure.account }
            uid = value
        }
        guard let uid else { throw Failure.account }
        return uid
    }

    // No substitutions from the request. Check the shell's actual Linux credentials
    // before looking up any tool. Neither the tools nor os-release are executed.
    private static let command = #"""
    exec /bin/sh -c '
    uid=$(/usr/bin/id -u) || exit 1
    real=$(/usr/bin/id -ru) || exit 1
    case "$uid" in ""|0*|*[!0-9]*) exit 1 ;; esac
    [ "$uid" = "$real" ] && [ "$uid" = "$BS_EXPECTED_UID" ] || exit 1
    printf "%s\n" "$uid"
    for tool in cc gcc clang swiftc xtool ld64.lld; do
        found=0
        for dir in /usr/local/swift/usr/bin /opt/swift/usr/bin /usr/local/bin /usr/bin /bin; do
            if [ -f "$dir/$tool" ] && [ -x "$dir/$tool" ]; then found=1; break; fi
        done
        printf "%s" "$found"
    done
    printf "\n"
    if [ -x /usr/bin/uname ]; then exec /usr/bin/uname -sm; fi
    exec /bin/uname -sm
    '
    """#

    private static func decode(_ data: Data, uid: UInt32) throws -> [String: BSValue] {
        guard let text = String(data: data, encoding: .ascii) else { throw Failure.output }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count == 4, lines[0] == String(uid), lines[3].isEmpty,
              lines[2].hasPrefix("Linux ") else { throw Failure.output }
        let arch = String(lines[2].dropFirst(6))
        guard ["aarch64", "arm64", "x86_64", "armv7l", "riscv64"].contains(arch) else { throw Failure.output }
        let keys = ["cc", "gcc", "clang", "swiftc", "xtool", "ld64_lld"]
        guard lines[1].count == keys.count else { throw Failure.output }
        var result: [String: BSValue] = ["linux": .flag(true), "arch": .text(arch), "distro": .text("ubuntu")]
        for (key, bit) in zip(keys, lines[1]) {
            guard bit == "0" || bit == "1" else { throw Failure.output }
            result[key] = .flag(bit == "1")
        }
        return result
    }

    private static func check(runtime: LinuxRuntime, user: String, uid: UInt32) async throws -> [String: BSValue] {
        let input = try Channel()
        input.writer.close() // EOF only; never attach an existing session or its descriptors.
        defer { input.reader.close() }
        let output = try Channel()
        defer { output.close() }
        let errors = try Channel()
        defer { errors.close() }
        try Task.checkCancellation()
        let process = try await runtime.login(
            user: user,
            standardInput: input.reader,
            standardOutput: output.writer,
            standardError: errors.writer,
            workingDirectory: "/",
            command: command,
            environment: ["LC_ALL": "C", "LANG": "C", "PATH": "/usr/bin:/bin",
                          "BASH_ENV": "", "ENV": "", "BS_EXPECTED_UID": String(uid)]
        )

        // Kit waits for both forwarders in termination. Do not let cancellation
        // interrupt the readers or close the pipes under a successful last write.
        let stdout = Task.detached { await output.drain(limit: 96) }
        let stderr = Task.detached { await errors.drain(limit: 0) }
        let stop = Stop()
        let termination = await withTaskCancellationHandler {
            await process.termination
        } onCancel: {
            stop.request(process)
        }
        output.writer.close()
        errors.writer.close()
        let data = await stdout.value
        _ = await stderr.value
        switch termination {
        case .exited(0):
            guard let data else { throw Failure.output }
            return try decode(data, uid: uid)
        case .signaled(.kill) where stop.sent:
            throw CancellationError()
        default:
            throw Failure.execution
        }
    }

    // onCancel can overlap termination. A cancellation request alone, or an
    // unrelated abnormal exit, must not be reported as a confirmed stop.
    private nonisolated final class Stop: @unchecked Sendable {
        private let lock = NSLock()
        private var delivered = false

        func request(_ process: LinuxProcess) {
            lock.lock()
            defer { lock.unlock() }
            delivered = (try? process.send(.kill)) != nil
        }

        var sent: Bool {
            lock.lock()
            defer { lock.unlock() }
            return delivered
        }
    }

    private nonisolated struct Channel: Sendable {
        let reader: PipeReader
        let writer: PipeWriter

        init() throws {
            var fds: [Int32] = [-1, -1]
            guard Darwin.pipe(&fds) == 0 else { throw Failure.pipe }
            guard Darwin.fcntl(fds[0], F_SETFD, FD_CLOEXEC) == 0,
                  Darwin.fcntl(fds[1], F_SETFD, FD_CLOEXEC) == 0 else {
                Darwin.close(fds[0])
                Darwin.close(fds[1])
                throw Failure.pipe
            }
            reader = PipeReader(fileDescriptor: fds[0])
            writer = PipeWriter(fileDescriptor: fds[1])
        }

        func close() {
            writer.close()
            reader.close()
        }

        func drain(limit: Int) async -> Data? {
            var data = Data()
            var overflow = false
            do {
                while let chunk = try await reader.read() {
                    if !overflow, chunk.count <= limit - data.count {
                        data.append(chunk)
                    } else {
                        overflow = true // Keep draining, but never accept a truncated result.
                    }
                }
                return overflow ? nil : data
            } catch {
                close()
                return nil
            }
        }
    }
}
#endif
