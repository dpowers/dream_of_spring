//
//  ActivityState.swift
//  Dream Of Spring
//
import Foundation

nonisolated enum ActivityState: String, Equatable, Sendable {
    case active, inactive, unknown

    static func sample(status: Int32, value: UInt32, bytes: UInt32) -> Self {
        guard status == 0, bytes == MemoryLayout<UInt32>.size else { return .unknown }
        return value == 0 ? .inactive : .active
    }

    /// Check the reported allocation size *before* passing a buffer to
    /// CoreAudio or CoreMediaIO. A partial ID must not be rounded down.
    static func objectCount<ID>(bytes: UInt32, of type: ID.Type) -> Int? {
        let stride = MemoryLayout<ID>.stride
        guard Int(bytes).isMultiple(of: stride) else { return nil }
        return Int(bytes) / stride
    }

    static func combined(_ states: [Self]) -> Self {
        if states.contains(.active) { return .active }
        if states.contains(.unknown) { return .unknown }
        return .inactive
    }
}

/// Require a continuous period of confirmed inactivity, including at startup.
/// A monotonic clock prevents wall-clock changes from shortening this window.
nonisolated struct ActivityClearance {
    static let quietSeconds: TimeInterval = 120
    private var inactiveWindow: (start: TimeInterval, last: TimeInterval)?
    private(set) var remainingSeconds: TimeInterval = quietSeconds

    mutating func permitsSleep(state: ActivityState, uptime: TimeInterval) -> Bool {
        guard state == .inactive, uptime.isFinite else {
            inactiveWindow = nil
            remainingSeconds = Self.quietSeconds
            return false
        }
        let start = inactiveWindow.flatMap { uptime >= $0.last ? $0.start : nil } ?? uptime
        inactiveWindow = (start, uptime)
        remainingSeconds = max(0, Self.quietSeconds - (uptime - start))
        return remainingSeconds == 0
    }
}
