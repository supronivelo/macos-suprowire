import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

enum SpawnError: Error {
    case timeout
    case tooLarge
    case failed
}

private let ignorePipeSignal: Void = {
    // A child can exit before reading stdin. Report EPIPE instead of dying.
    signal(SIGPIPE, SIG_IGN)
}()

/// Run one program with an argument array, never through a shell. Writes
/// `body` to stdin, collects at most `limit` bytes of stdout and discards
/// stderr. The whole exchange, including the exit, shares one deadline.
func spawn(_ path: String, _ args: [String], environment: [String: String], body: [UInt8],
           timeout: Double, limit: Int) throws -> (output: Data, status: Int32, unwritten: Int) {
    _ = ignorePipeSignal
    let deadline = Date().timeIntervalSinceReferenceDate + timeout
    func left() -> Double { deadline - Date().timeIntervalSinceReferenceDate }

    #if !canImport(Darwin)
    // Glibc has no POSIX_SPAWN_CLOEXEC_DEFAULT. Keep pipe creation and spawn
    // atomic so a concurrent directory worker never inherits these pipes.
    spawnLock.lock()
    var locked = true
    defer { if locked { spawnLock.unlock() } }
    #endif
    var input: [Int32] = [-1, -1]
    var output: [Int32] = [-1, -1]
    guard makePipe(&input), makePipe(&output) else {
        for fd in input + output where fd >= 0 { close(fd) }
        throw SpawnError.failed
    }

    #if canImport(Darwin)
    var actions: posix_spawn_file_actions_t?
    var attributes: posix_spawnattr_t?
    #else
    var actions = posix_spawn_file_actions_t()
    var attributes = posix_spawnattr_t()
    #endif
    posix_spawn_file_actions_init(&actions)
    posix_spawnattr_init(&attributes)
    defer {
        posix_spawn_file_actions_destroy(&actions)
        posix_spawnattr_destroy(&attributes)
    }
    posix_spawn_file_actions_adddup2(&actions, input[0], 0)
    posix_spawn_file_actions_adddup2(&actions, output[1], 1)
    posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
    var defaults = sigset_t()
    sigemptyset(&defaults)
    sigaddset(&defaults, SIGPIPE)
    posix_spawnattr_setsigdefault(&attributes, &defaults)
    var flags = Int16(POSIX_SPAWN_SETSIGDEF)
    #if canImport(Darwin)
    // Inherit only the descriptors named above, even while other threads spawn.
    flags |= Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)
    #endif
    posix_spawnattr_setflags(&attributes, flags)

    let argv: [UnsafeMutablePointer<CChar>?] = ([path] + args).map { strdup($0) } + [nil]
    let envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
    defer {
        for p in argv { free(p) }
        for p in envp { free(p) }
    }
    var pid: pid_t = 0
    let spawned = posix_spawn(&pid, path, &actions, &attributes, argv, envp)
    close(input[0])
    close(output[1])
    #if !canImport(Darwin)
    spawnLock.unlock()
    locked = false
    #endif
    var stdinFD = input[1]
    let stdoutFD = output[0]
    defer {
        if stdinFD >= 0 { close(stdinFD) }
        close(stdoutFD)
    }
    guard spawned == 0 else { throw SpawnError.failed }

    var reaped = false
    var status: Int32 = 0
    defer {
        if !reaped {
            kill(pid, SIGKILL)
            var ignored: Int32 = 0
            while waitpid(pid, &ignored, 0) < 0 && errno == EINTR {}
        }
    }

    _ = fcntl(stdinFD, F_SETFL, fcntl(stdinFD, F_GETFL) | O_NONBLOCK)
    var pending = body[...]
    if pending.isEmpty { close(stdinFD); stdinFD = -1 }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 65536)

    reading: while true {
        let remaining = left()
        guard remaining > 0 else { throw SpawnError.timeout }
        var fds = [pollfd(fd: stdoutFD, events: Int16(POLLIN), revents: 0)]
        if stdinFD >= 0 { fds.append(pollfd(fd: stdinFD, events: Int16(POLLOUT), revents: 0)) }
        let ready = poll(&fds, nfds_t(fds.count), Int32(min(remaining * 1000 + 1, 60_000)))
        if ready < 0 {
            if errno == EINTR { continue }
            throw SpawnError.failed
        }
        if fds.count > 1, fds[1].revents != 0 {
            let written = pending.withUnsafeBytes { write(stdinFD, $0.baseAddress, $0.count) }
            if written > 0 {
                pending = pending.dropFirst(written)
            } else if written < 0, errno != EAGAIN, errno != EINTR {
                // The CLI can reject a request before consuming stdin.
                close(stdinFD); stdinFD = -1
            }
            if pending.isEmpty, stdinFD >= 0 { close(stdinFD); stdinFD = -1 }
        }
        if fds[0].revents != 0 {
            let n = read(stdoutFD, &buffer, buffer.count)
            if n == 0 { break reading }
            if n < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                throw SpawnError.failed
            }
            data.append(buffer, count: n)
            if data.count > limit { throw SpawnError.tooLarge }
        }
    }

    while true {
        let result = waitpid(pid, &status, WNOHANG)
        if result == pid { reaped = true; break }
        if result < 0 && errno != EINTR { throw SpawnError.failed }
        guard left() > 0 else { throw SpawnError.timeout }
        usleep(2000)
    }
    let code: Int32
    if status & 0x7f == 0 {
        code = (status >> 8) & 0xff
    } else {
        code = -(status & 0x7f)
    }
    return (data, code, pending.count)
}

private let spawnLock = NSLock()

private func makePipe(_ fds: inout [Int32]) -> Bool {
    guard pipe(&fds) == 0 else { return false }
    for fd in fds { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
    return true
}
