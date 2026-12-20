//
//  ClosedLidLease.swift
//  Dream Of Spring
//
import Foundation

/// Serialized by the helper's queue; all side effects are injected for tests.
/// The journal is written BEFORE changing the system, and removed only AFTER
/// restoring it. A restarted helper can therefore recover a half-finished change.
nonisolated final class ClosedLidLease {
    private(set) var ownsOverride: Bool
    private(set) var expiresAt: TimeInterval = 0
    private(set) var error = ""
    private let readDisabled: () -> Bool?
    private let writeDisabled: (Bool) -> Bool
    private let journal: (Bool) -> Bool

    init(recovering: Bool, readDisabled: @escaping () -> Bool?,
         writeDisabled: @escaping (Bool) -> Bool, journal: @escaping (Bool) -> Bool) {
        ownsOverride = recovering
        self.readDisabled = readDisabled
        self.writeDisabled = writeDisabled
        self.journal = journal
    }

    @discardableResult
    func renew(seconds: TimeInterval, now: TimeInterval, permitted: Bool) -> Bool {
        guard permitted, seconds.isFinite, seconds > 0, now.isFinite else { return release() }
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
            guard journal(true) else {
                error = "Keep Awake couldn’t save the settings needed to restore sleep."
                return false
            }
            ownsOverride = true
            guard writeDisabled(true), readDisabled() == true else {
                guard release() else { return false }
                error = "Couldn’t confirm closed-lid protection. Keep the lid open."
                return false
            }
        } else if !disabled {
            guard release() else { return false }
            error = "Sleep was re-enabled elsewhere. Check other keep-awake apps."
            return false
        }
        expiresAt = now + min(seconds, ClosedLidService.maximumLeaseSeconds)
        error = ""
        return true
    }

    @discardableResult
    func expire(now: TimeInterval, permitted: Bool) -> Bool {
        guard ownsOverride, !permitted || !now.isFinite || now >= expiresAt else { return true }
        return release()
    }

    @discardableResult
    func release() -> Bool {
        expiresAt = 0
        guard ownsOverride else { return true }
        // Do not discard ownership on failure: the watchdog must keep retrying.
        guard writeDisabled(false), readDisabled() == false else {
            error = "Couldn’t restore normal sleep. The helper will try again."
            return false
        }
        guard journal(false) else {
            error = "Sleep restored. The helper will retry removing its recovery file."
            return false
        }
        ownsOverride = false
        error = ""
        return true
    }
}
