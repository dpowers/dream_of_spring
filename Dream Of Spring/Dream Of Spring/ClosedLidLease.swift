//
//  ClosedLidLease.swift
//  Dream Of Spring
//
import Foundation

/// Serialized by the helper's queue; all side effects are injected for tests.
/// The journal is written BEFORE changing the system, and removed only AFTER
/// restoring it. A restarted helper can therefore recover a half-finished change.
nonisolated final class ClosedLidLease {
    private enum Phase { case idle, active, restoring, removingJournal }
    private var phase: Phase
    /// Includes unfinished cleanup that the watchdog must retry.
    var ownsOverride: Bool { phase != .idle }
    /// Consecutive failures. A helper that keeps failing can restart, because
    /// the journal lets the new process finish the restoration.
    private(set) var failedRestorations = 0
    private(set) var expiresAt: TimeInterval = 0
    private(set) var error = ""
    private let readDisabled: () -> Bool?
    private let writeDisabled: (Bool) -> Bool
    private let journal: (Bool) -> Bool

    init(recovering: Bool, readDisabled: @escaping () -> Bool?,
         writeDisabled: @escaping (Bool) -> Bool, journal: @escaping (Bool) -> Bool) {
        phase = recovering ? .restoring : .idle
        self.readDisabled = readDisabled
        self.writeDisabled = writeDisabled
        self.journal = journal
    }

    /// Time spent behind other helper work must count against the original
    /// request. The battery limit, by contrast, was just sampled.
    static func remainingDuration(seconds: TimeInterval, receivedAt: TimeInterval, now: TimeInterval,
                                  batteryRemaining: TimeInterval?) -> TimeInterval {
        let remaining = min(seconds, ClosedLidService.maximumLeaseSeconds) - (now - receivedAt)
        return max(0, min(remaining, batteryRemaining ?? .infinity))
    }

    @discardableResult
    func renew(seconds: TimeInterval, now: TimeInterval, permitted: Bool,
               clock: (() -> TimeInterval)? = nil) -> Bool {
        guard permitted, seconds.isFinite, seconds > 0, now.isFinite else {
            if release() { error = "Keep Awake couldn’t renew protection." }
            return false
        }
        let deadline = now + min(seconds, ClosedLidService.maximumLeaseSeconds)
        // Even a successful pmset call can take longer than the remaining
        // lease. Never start or acknowledge protection after its deadline.
        func stillValid() -> Bool {
            guard (clock?() ?? now) < deadline else {
                if release() { error = "Keep Awake expired before protection could be confirmed." }
                return false
            }
            return true
        }
        // A failed restoration must finish before another client can claim
        // the setting. In particular, don't adopt another app's override
        // while we're still trying to delete our old journal.
        if phase == .restoring || phase == .removingJournal {
            guard release() else { return false }
        }
        guard let disabled = readDisabled() else {
            guard release() else { return false }
            error = "Can’t check whether macOS allows sleep. Keep the lid open."
            return false
        }
        if !ownsOverride {
            guard !disabled else {
                error = "Sleep is already disabled. Check other keep-awake apps."
                return false
            }
            guard stillValid() else { return false }
            guard journal(true) else {
                // The file can exist even if saving it couldn't be confirmed.
                // Left behind, it would make the next helper clear an override
                // that belongs to another app.
                phase = .removingJournal
                if release() { error = "Keep Awake couldn’t save the settings needed to restore sleep." }
                return false
            }
            phase = .removingJournal
            guard stillValid() else { return false }
            phase = .restoring
            guard writeDisabled(true), (clock?() ?? now) < deadline, readDisabled() == true else {
                guard release() else { return false }
                error = "Couldn’t confirm closed-lid protection. Keep the lid open."
                return false
            }
        } else if !disabled {
            phase = .removingJournal
            guard release() else { return false }
            error = "Sleep was re-enabled elsewhere. Check other keep-awake apps."
            return false
        }
        guard stillValid() else { return false }
        phase = .active
        expiresAt = deadline
        error = ""
        return true
    }

    @discardableResult
    func expire(now: TimeInterval, permitted: Bool) -> Bool {
        guard ownsOverride, phase != .active || !permitted || !now.isFinite || now >= expiresAt else { return true }
        return release()
    }

    @discardableResult
    func release() -> Bool {
        expiresAt = 0
        error = ""
        guard ownsOverride else { return true }
        // Do not discard ownership on failure: the watchdog must keep retrying.
        if phase != .removingJournal {
            phase = .restoring
            guard writeDisabled(false), readDisabled() == false else {
                failedRestorations += 1
                error = "Couldn’t restore normal sleep. The helper will try again."
                return false
            }
            failedRestorations = 0
            // A later retry must not change a setting that another utility
            // may have acquired after we verified restoration.
            phase = .removingJournal
        }
        guard journal(false) else {
            error = "Sleep restored. The helper will retry removing its recovery file."
            return false
        }
        phase = .idle
        return true
    }
}
