//
//  ClosedLidSleepMonitor.swift
//  Dream Of Spring
//
import Foundation

/// Decides when to finish a lid close that Keep Awake held back.
///
/// macOS checks the lid only when it moves, or when power or displays change.
/// Allowing sleep again isn't one of those moments. Without this, a Mac whose
/// protection ended with the lid closed would keep running in a bag until it
/// went idle, or indefinitely if another app was preventing idle sleep.
nonisolated struct ClosedLidSleepMonitor: Equatable, Sendable {
    /// Ride out short gaps, such as an app replacing its assertion. Also the
    /// time without input that shows nobody is using the Mac.
    static let delaySeconds: TimeInterval = 15

    /// When sleep is due, or `nil` if macOS is in charge of the lid.
    private(set) var dueAt: TimeInterval?
    private var wasHeld = false
    private var externalDisplaySeen = false

    /// - Parameters:
    ///   - overrideHeld: whether our own override is in force. Lids closed at
    ///     any other time are up to macOS, or to another keep-awake utility.
    ///   - protectionWanted: whether an app or timer is still asking for it.
    ///   - closingCausesSleep: macOS's own answer from the last time the lid or
    ///     the power source changed.
    ///   - anotherAppAsks: whether any app is asking to keep the Mac awake.
    mutating func update(overrideHeld: Bool, protectionWanted: Bool, lid: LidState,
                         closingCausesSleep: Bool?, externalDisplay: Bool?,
                         anotherAppAsks: Bool, now: TimeInterval) {
        // The lid can close after one check while the override ends before the
        // next one. If macOS did handle that close, the Mac is already asleep.
        let held = overrideHeld || wasHeld
        wasHeld = overrideHeld
        if externalDisplay == true { externalDisplaySeen = held } else if lid != .closed { externalDisplaySeen = false }
        // macOS's answer stays “no” after a display is disconnected while the
        // lid is closed, or after another utility stops allowing closed-lid
        // use. Such a utility would still be asking to keep the Mac awake.
        let sleepsWhenClosed = closingCausesSleep == true
            || (closingCausesSleep == false && (externalDisplaySeen || !anotherAppAsks))
        guard lid == .closed, externalDisplay == false, sleepsWhenClosed else {
            dueAt = nil
            return
        }
        // If the helper stops responding while protection is still wanted, a
        // retry may succeed. Don't sleep in the meantime.
        if overrideHeld || (held && dueAt == nil) || (protectionWanted && dueAt != nil) { dueAt = now + Self.delaySeconds }
    }

    /// Someone typing with the lid closed is using the Mac some other way.
    func isDue(now: TimeInterval, idleSeconds: TimeInterval?) -> Bool {
        guard let dueAt, let idleSeconds else { return false }
        return now >= dueAt && idleSeconds >= Self.delaySeconds
    }
}
