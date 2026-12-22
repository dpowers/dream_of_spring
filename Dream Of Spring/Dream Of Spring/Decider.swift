import Foundation

nonisolated struct EnforcerSnapshot: Equatable, Sendable {
    var idleSeconds: TimeInterval
    var configuredTimeoutSeconds: TimeInterval
    /// True when a full sample found at least one blocker that takes part in
    /// enforcement, or a standalone program with a time limit. Whitelist
    /// exemptions are applied separately, through `enforcementDeadlineSeconds`.
    var hasActiveBlocker: Bool
    /// True when any process is capturing from a camera or microphone. A
    /// forced sleep would kill the live call/recording, and the processes
    /// holding the real keep-awake assertions for calls are daemons the
    /// whitelist can never match. This vetoes normal enforcement; battery
    /// reserve deadlines still take precedence.
    var isCaptureActive: Bool
    var secondsSinceLastSleepAttempt: TimeInterval
    var isPaused: Bool
    /// Shared system-wide deadline, including whitelist exemptions and grace.
    var enforcementDeadlineSeconds: TimeInterval? = nil
    var isMeetingProtected: Bool = false
    var batteryIdleSeconds: TimeInterval = 0
    var batteryIdleLimitSeconds: TimeInterval? = nil
    var isClosedLidProtected: Bool = false
    /// Closed-lid protection ended with the lid closed; see `ClosedLidSleepMonitor`.
    var isLidCloseDue: Bool = false
}

nonisolated enum EnforcerAction: Equatable, Sendable {
    case doNothing
    case requestSleep
}

nonisolated enum Decider {
    /// Small buffer past the configured timeout — avoids racing the OS by a fraction.
    static let graceSeconds: TimeInterval = 15

    /// After a sleep request that didn't take, wait this long before trying again.
    static let cooldownSeconds: TimeInterval = 120

    static func decide(_ s: EnforcerSnapshot) -> EnforcerAction {
        if s.secondsSinceLastSleepAttempt < cooldownSeconds { return .doNothing }
        if let limit = s.batteryIdleLimitSeconds, s.batteryIdleSeconds >= limit {
            return .requestSleep
        }
        if s.isClosedLidProtected { return .doNothing }
        // What macOS would have done when the lid closed, whatever the pause,
        // policies, blockers or sleep timer.
        if s.isLidCloseDue { return .requestSleep }
        if s.isPaused { return .doNothing }
        if s.configuredTimeoutSeconds == 0 { return .doNothing }
        if s.isCaptureActive || s.isMeetingProtected { return .doNothing }
        if !s.hasActiveBlocker { return .doNothing }
        let deadline = s.enforcementDeadlineSeconds ?? (s.configuredTimeoutSeconds + graceSeconds)
        if !deadline.isFinite || s.idleSeconds < deadline { return .doNothing }
        return .requestSleep
    }
}
