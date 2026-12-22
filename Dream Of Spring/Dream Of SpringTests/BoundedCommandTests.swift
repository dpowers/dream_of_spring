//
//  BoundedCommandTests.swift
//  Dream Of SpringTests
//
import Foundation
import Testing
@testable import Dream_Of_Spring

struct BoundedCommandTests {
    /// Regression: `pmset -a disablesleep` prints nothing, and treating that as
    /// failure made every closed-lid write and restore look like it failed.
    @Test func silentSuccessReturnsEmptyOutput() {
        #expect(BoundedCommand.run("/usr/bin/true", []) == .success(""))
    }

    @Test func returnsStandardOutput() {
        #expect(BoundedCommand.run("/bin/echo", ["SleepDisabled", "0"]) == .success("SleepDisabled 0\n"))
    }

    @Test func drainsOutputLargerThanPipeCapacity() throws {
        let count = 262_144
        let output = try BoundedCommand.run("/usr/bin/head", ["-c", String(count), "/dev/zero"]).get()
        #expect(output.utf8.count == count)
    }

    @Test func descendantHoldingOutputOpenCannotBypassDeadline() {
        let result = BoundedCommand.run("/bin/sh", ["-c", "/bin/sleep 2 & echo done"], timeout: 0.2)
        #expect(result == .failure(.timedOut))
    }

    @Test func nonzeroExitFails() {
        #expect(BoundedCommand.run("/usr/bin/false", []) == .failure(.exit(1)))
    }

    @Test func missingExecutableFailsToLaunch() {
        guard case .failure(.launch) = BoundedCommand.run("/nonexistent/command", []) else {
            Issue.record("expected a launch failure")
            return
        }
    }

    @Test func stalledCommandTimesOut() {
        let started = ProcessInfo.processInfo.systemUptime
        #expect(BoundedCommand.run("/bin/sleep", ["10"], timeout: 0.2) == .failure(.timedOut))
        #expect(ProcessInfo.processInfo.systemUptime - started < 2)
    }

    /// Regression: the helper runs commands on a dispatch queue, where each
    /// one used to leave its pipe open. After a few thousand renewals pmset
    /// couldn't start, and sleep stayed disabled.
    @Test func repeatedCommandsOnADispatchQueueLeaveNothingBehind() async {
        let leaked: (descriptors: Int, children: Int) = await withCheckedContinuation { continuation in
            DispatchQueue(label: "BoundedCommandTests").async {
                let before = Self.openDescriptors()
                for index in 0..<200 {
                    // Every way out has to clean up, not just success.
                    switch index % 4 {
                    case 0: _ = BoundedCommand.run("/usr/bin/true", [])
                    case 1: _ = BoundedCommand.run("/usr/bin/false", [])
                    case 2: _ = BoundedCommand.run("/nonexistent/command", [])
                    default: _ = BoundedCommand.run("/bin/sleep", ["10"], timeout: 0)
                    }
                }
                continuation.resume(returning: (Self.openDescriptors() - before, Self.childProcesses(named: "sleep")))
            }
        }
        // Other tests share this process, so allow for a few of their files.
        #expect(leaked.descriptors < 50)
        #expect(leaked.children < 10)
    }

    @Test func ignoredTerminationSignalIsNotInherited() {
        let previous = signal(SIGTERM, SIG_IGN)
        defer { signal(SIGTERM, previous) }
        let result = BoundedCommand.run("/bin/sh", ["-c", "kill -TERM $$; echo survived"])
        #expect(result == .failure(.exit(SIGTERM)))
    }

    @Test func childThatRefusesToStopIsKilledWithinTheLimit() {
        let started = ProcessInfo.processInfo.systemUptime
        let result = BoundedCommand.run("/bin/sh", ["-c", "trap '' TERM; while :; do :; done"], timeout: 0.2)
        #expect(result == .failure(.timedOut))
        #expect(ProcessInfo.processInfo.systemUptime - started < 2)
    }

    private nonisolated static func openDescriptors() -> Int {
        (0..<getdtablesize()).filter { fcntl($0, F_GETFD) != -1 }.count
    }

    private nonisolated static func childProcesses(named name: String) -> Int {
        var pids = [pid_t](repeating: 0, count: 4096)
        let count = Int(proc_listchildpids(getpid(), &pids, Int32(pids.count * MemoryLayout<pid_t>.stride)))
        return pids.prefix(max(0, count)).filter { pid in
            var buffer = [CChar](repeating: 0, count: 256)
            proc_name(pid, &buffer, UInt32(buffer.count))
            return String(cString: buffer) == name
        }.count
    }
}
