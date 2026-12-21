//
//  BoundedCommand.swift
//  Dream Of Spring
//
import Darwin
import Foundation

/// Runs a fixed executable with a time limit, in both the app and the helper.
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

    /// Returns standard output on a zero exit. Commands that print nothing
    /// (such as `pmset -a disablesleep 0`) succeed with an empty string.
    static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval = 2) -> Result<String, Failure> {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        // Drain while the child runs so full pipes don't block it. Reads must
        // also honor the deadline if a descendant inherits the write end.
        let fd = pipe.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return .failure(.unreadableOutput) }
        do { try process.run() } catch { return .failure(.launch(error.localizedDescription)) }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        var reachedEOF = false
        while !reachedEOF || process.isRunning {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                stop(process)
                return .failure(.timedOut)
            }
            if !reachedEOF {
                let count = read(fd, &buffer, buffer.count)
                if count > 0 {
                    data.append(buffer, count: count)
                    continue
                }
                if count == 0 {
                    reachedEOF = true
                    continue
                }
                if errno != EAGAIN && errno != EINTR {
                    stop(process)
                    return .failure(.unreadableOutput)
                }
            }
            usleep(10_000)
        }
        guard process.terminationStatus == 0 else { return .failure(.exit(process.terminationStatus)) }
        guard let output = String(data: data, encoding: .utf8) else { return .failure(.unreadableOutput) }
        return .success(output)
    }

    private static func stop(_ process: Process) {
        if process.isRunning {
            process.terminate()
            usleep(100_000)
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }
}
