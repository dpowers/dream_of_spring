//
//  BoundedCommand.swift
//  Dream Of Spring
//
import Darwin
import Foundation
import os

/// Runs a fixed executable with a time limit, in both the app and the helper.
///
/// Uses posix_spawn because Foundation's Process relies on a run loop to clean
/// up. The helper only has dispatch queues, where each command left a pipe
/// descriptor and memory behind. At one command every two seconds, the helper
/// reached its descriptor limit within hours, couldn't start pmset, and left
/// sleep disabled.
nonisolated enum BoundedCommand {
    enum Failure: Error, Equatable, CustomStringConvertible {
        case launch(String)
        case timedOut
        case exit(Int32)
        case unreadableOutput

        var description: String {
            switch self {
            case .launch(let reason): "could not launch: \(reason)"
            case .timedOut: "timed out"
            case .exit(let status): "exited with status \(status)"
            case .unreadableOutput: "produced unreadable output"
            }
        }
    }

    private static let pollMicroseconds: useconds_t = 10_000
    /// Killed children that hadn't exited yet. Checked again on later runs so
    /// that a stuck one can neither block the caller nor stay a zombie.
    private static let unreaped = OSAllocatedUnfairLock(initialState: [pid_t]())

    /// Returns standard output on a zero exit. Commands that print nothing
    /// (such as `pmset -a disablesleep 0`) succeed with an empty string.
    /// An exit caused by a signal reports the signal number as the status.
    static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval = 2) -> Result<String, Failure> {
        unreaped.withLock { $0.removeAll { waitpid($0, nil, WNOHANG) != 0 } }

        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { return .failure(.launch(reason(errno))) }
        let (output, childOutput) = (ends[0], ends[1])
        defer { close(output) }
        // Other processes launched by the app must not inherit either end.
        // Drain while the child runs so full pipes don't block it. Reads must
        // also honor the deadline if a descendant inherits the write end.
        guard fcntl(output, F_SETFD, FD_CLOEXEC) == 0, fcntl(childOutput, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(output, F_SETFL, O_NONBLOCK) == 0 else {
            close(childOutput)
            return .failure(.unreadableOutput)
        }
        let launched = spawn(executable, arguments, output: childOutput)
        close(childOutput)
        let child: pid_t
        switch launched {
        case .success(let pid): child = pid
        case .failure(let failure): return .failure(failure)
        }

        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        var reachedEOF = false
        var status: Int32?
        while true {
            if status == nil { status = exitStatus(of: child) }
            if reachedEOF, let status {
                guard status == 0 else { return .failure(.exit(status)) }
                guard let text = String(data: data, encoding: .utf8) else { return .failure(.unreadableOutput) }
                return .success(text)
            }
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                if status == nil { stop(child) }
                return .failure(.timedOut)
            }
            if !reachedEOF {
                let count = read(output, &buffer, buffer.count)
                if count > 0 {
                    data.append(buffer, count: count)
                    continue
                }
                if count == 0 {
                    reachedEOF = true
                    continue
                }
                if errno != EAGAIN && errno != EINTR {
                    if status == nil { stop(child) }
                    return .failure(.unreadableOutput)
                }
            }
            usleep(pollMicroseconds)
        }
    }

    private static func reason(_ code: Int32) -> String { String(cString: strerror(code)) }

    private static func spawn(_ executable: String, _ arguments: [String], output: Int32) -> Result<pid_t, Failure> {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        var code = posix_spawn_file_actions_init(&actions)
        guard code == 0 else { return .failure(.launch(reason(code))) }
        defer { posix_spawn_file_actions_destroy(&actions) }
        code = posix_spawnattr_init(&attributes)
        guard code == 0 else { return .failure(.launch(reason(code))) }
        defer { posix_spawnattr_destroy(&attributes) }

        // The helper ignores SIGTERM, and ignored signals survive exec. Reset
        // them or the child couldn't be asked to stop. Only the descriptors
        // set up below reach the child.
        var noSignals = sigset_t()
        var defaultSignals = sigset_t()
        sigemptyset(&noSignals)
        sigemptyset(&defaultSignals)
        for signal in [SIGHUP, SIGINT, SIGQUIT, SIGPIPE, SIGTERM, SIGCHLD] { sigaddset(&defaultSignals, signal) }
        let flags = POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF
        // Claim standard output first: the pipe may itself occupy a standard
        // descriptor that the later actions replace.
        let setup = [
            posix_spawnattr_setflags(&attributes, Int16(flags)),
            posix_spawnattr_setsigmask(&attributes, &noSignals),
            posix_spawnattr_setsigdefault(&attributes, &defaultSignals),
            output == STDOUT_FILENO
                ? posix_spawn_file_actions_addinherit_np(&actions, output)
                : posix_spawn_file_actions_adddup2(&actions, output, STDOUT_FILENO),
            posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0),
            posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0),
        ]
        if let failed = setup.first(where: { $0 != 0 }) { return .failure(.launch(reason(failed))) }

        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        let environment = ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (argv + environment).forEach { free($0) } }
        var pid: pid_t = 0
        code = posix_spawn(&pid, executable, &actions, &attributes, argv, environment)
        return code == 0 ? .success(pid) : .failure(.launch(reason(code)))
    }

    /// Reaps the child if it has exited. Until then its PID cannot be reused,
    /// so signalling a child that this hasn't reported as finished is safe.
    private static func exitStatus(of child: pid_t) -> Int32? {
        var status: Int32 = 0
        let result = waitpid(child, &status, WNOHANG)
        if result == 0 || (result == -1 && errno == EINTR) { return nil }
        // Someone else collected the status, so success can't be confirmed.
        guard result == child else { return -1 }
        let signal = status & 0x7f
        return signal == 0 ? (status >> 8) & 0xff : signal
    }

    /// Never waits for longer than a fraction of a second, even for a child
    /// that cannot be killed yet: the helper's watchdog runs on this thread.
    private static func stop(_ child: pid_t) {
        for signal in [SIGTERM, SIGKILL] {
            kill(child, signal)
            for _ in 0..<10 {
                if exitStatus(of: child) != nil { return }
                usleep(pollMicroseconds)
            }
        }
        unreaped.withLock { $0.append(child) }
    }
}
