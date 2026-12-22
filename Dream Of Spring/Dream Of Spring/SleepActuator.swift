import Foundation
import IOKit
import IOKit.pwr_mgt
import os

enum SleepActuator {
    private static let logger = Logger(subsystem: "art.gardenplanner.dream-of-spring", category: "actuator")

    /// macOS drops an idle sleep that comes due while sleep is disabled and
    /// doesn't schedule another when sleep is allowed again. It does schedule
    /// one when the last assertion against idle sleep ends, so hold one briefly.
    /// Has no effect while others are held; the last of those does the same.
    static func restartIdleSleepTimer() {
        guard !EnforcementRuntime.isDisabled else { return }
        var assertion = IOPMAssertionID(0)
        let result = IOPMAssertionCreateWithName("PreventUserIdleSystemSleep" as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn), "Restarting the idle sleep timer" as CFString, &assertion)
        guard result == kIOReturnSuccess else {
            logger.error("Couldn’t restart the idle sleep timer: \(result, privacy: .public)")
            return
        }
        Task {
            try? await Task.sleep(for: .seconds(1))
            IOPMAssertionRelease(assertion)
        }
    }

    /// Asks the system to sleep now. Equivalent to `pmset sleepnow`. Overrides
    /// `PreventUserIdleSystemSleep` assertions because this is a user-initiated
    /// sleep request, not an idle-driven one. Returns true on success so the
    /// enforcer can surface a persistent failure in the menu rather than
    /// silently looping every cooldown interval.
    static func sleepNow() -> Bool {
        guard !EnforcementRuntime.isDisabled else { return false }
        let port = IOPMFindPowerManagement(kIOMainPortDefault)
        guard port != 0 else {
            logger.error("IOPMFindPowerManagement returned 0 — no root power management port")
            return false
        }
        defer { IOServiceClose(port) }
        let kr = IOPMSleepSystem(port)
        if kr == kIOReturnSuccess {
            logger.info("IOPMSleepSystem succeeded")
            return true
        }
        logger.error("IOPMSleepSystem failed: kr=\(String(format: "0x%08x", kr), privacy: .public)")
        return false
    }
}
