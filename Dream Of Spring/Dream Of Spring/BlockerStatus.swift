//
//  BlockerStatus.swift
//  Dream Of Spring
//

import Foundation

/// What a single sleep-preventing assertion is actually achieving, given the
/// app's policies. Global vetoes (pause, capture, meetings, a Never timer)
/// are reported by the menu's Status line instead.
nonisolated enum BlockerStatus: Equatable, Sendable {
    /// The app asks to stay awake but Dream Of Spring sleeps the Mac anyway.
    /// Without Dream Of Spring, this app would block sleep.
    case overridden
    /// A policy lets this app keep the Mac awake. `remainingSeconds` is `nil`
    /// when nothing limits it; otherwise the idle time left before forced sleep.
    case keepingAwake(remainingSeconds: TimeInterval?, reason: Reason)

    enum Reason: Equatable, Sendable {
        case alwaysAllowed
        case allowedUpTo
        case closedLid
        /// Ordinary enforcement never forces sleep on account of
        /// `PreventSystemSleep` or standalone programs without a time limit.
        case notEnforced
    }

    var isKeepingAwake: Bool {
        if case .keepingAwake = self { return true }
        return false
    }

    var isClosedLid: Bool {
        if case .keepingAwake(_, .closedLid) = self { return true }
        return false
    }

    /// - Parameters:
    ///   - deadline: idle seconds at which this blocker's policy stops exempting
    ///     it (`.infinity` for always-allow); `nil` when no deadline exists.
    ///   - hasPolicy: whether the user saved a whitelist policy for this app.
    ///   - closedLidProtected: this blocker is eligible and the lid lease is active.
    ///   - closedLidRemainingSeconds: when that protection ends, if known.
    ///   - batteryRemainingSeconds: battery reserve allowance; it overrides every policy.
    ///   - forcedSleepRemainingSeconds: idle time left before another app's
    ///     request leads to forced sleep, which ends this program's too.
    static func evaluate(participatesInEnforcement: Bool, hasPolicy: Bool,
                         deadline: TimeInterval?, idleSeconds: TimeInterval,
                         closedLidProtected: Bool, closedLidRemainingSeconds: TimeInterval? = nil,
                         batteryRemainingSeconds: TimeInterval?,
                         forcedSleepRemainingSeconds: TimeInterval? = nil) -> BlockerStatus {
        if batteryRemainingSeconds == 0 { return .overridden }
        let battery = batteryRemainingSeconds
        if closedLidProtected {
            let remaining = [battery, closedLidRemainingSeconds].compactMap(\.self).min()
            return .keepingAwake(remainingSeconds: remaining, reason: .closedLid)
        }
        guard participatesInEnforcement else {
            let remaining = [battery, forcedSleepRemainingSeconds].compactMap(\.self).min()
            return remaining == 0 ? .overridden : .keepingAwake(remainingSeconds: remaining, reason: .notEnforced)
        }
        guard hasPolicy, let deadline, idleSeconds < deadline else { return .overridden }
        if !deadline.isFinite { return .keepingAwake(remainingSeconds: battery, reason: .alwaysAllowed) }
        let remaining = deadline - idleSeconds
        return .keepingAwake(remainingSeconds: min(remaining, battery ?? .infinity), reason: .allowedUpTo)
    }
}
