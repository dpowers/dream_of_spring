//
//  EnforcerReadings.swift
//  Dream Of Spring
//
import Foundation

struct EnforcerReadings {
    var idleSeconds: TimeInterval?
    var settings: PowerSettings?
    var blockers: [Blocker]
    var cameraActivity: ActivityState = .inactive
    var microphoneActivity: ActivityState = .inactive
    var meetingActivity: ActivityState = .inactive
    var battery: BatteryState? = nil
    var humanInputCount: UInt64? = nil
    var humanIdleSeconds: TimeInterval? = nil
    var lidState: LidState = .unavailable
    var assertionsAvailable: Bool = true

    static func read(ownLeaseActive: Bool = false) -> Self {
        let settings = PowerInfo.activeSettings(ownLeaseActive: ownLeaseActive)
        let assertions = PowerInfo.assertionSnapshot()
        let camera = CaptureActivity.cameraInUse()
        let microphone = CaptureActivity.microphoneInUse()
        let battery = PowerInfo.batteryState()
        let human = PowerInfo.humanActivity()
        // Read idle last so the pmset subprocess cannot leave an old HID sample.
        var result = Self(idleSeconds: PowerSafetyReadings.hidIdleSeconds(), settings: settings,
                          blockers: [], cameraActivity: camera, microphoneActivity: microphone,
                          battery: battery, humanInputCount: human.count, humanIdleSeconds: human.idle,
                          lidState: PowerSafetyReadings.lidIsClosed().map { $0 ? .closed : .open } ?? .unavailable)
        result.updateAssertions(assertions)
        return result
    }

    /// Countdown polling avoids invoking pmset and enumerating capture devices
    /// every second. Normal enforcement is only evaluated on full samples.
    func refreshingBatteryAndInput(refreshAssertions: Bool = false) -> Self {
        var result = self
        result.battery = PowerInfo.batteryState()
        let human = PowerInfo.humanActivity()
        result.humanInputCount = human.count
        result.humanIdleSeconds = human.idle
        result.idleSeconds = PowerSafetyReadings.hidIdleSeconds()
        result.lidState = PowerSafetyReadings.lidIsClosed().map { $0 ? .closed : .open } ?? .unavailable
        if refreshAssertions { result.updateAssertions(PowerInfo.assertionSnapshot()) }
        return result
    }

    /// A short call or a failed read between full polls must restart the
    /// meeting safety wait, even if the next full poll sees no meeting.
    mutating func updateAssertions(_ assertions: AssertionReadings?) {
        assertionsAvailable = assertions != nil
        blockers = assertions?.blockers ?? []
        meetingActivity = MeetingActivity.state(assertionReasons: assertions?.reasons)
    }
}

nonisolated struct PowerSettings: Equatable, Sendable {
    let timeoutSeconds: TimeInterval
    let source: String

    static func validated(timeout: TimeInterval?, sourceBefore: String?, sourceAfter: String?) -> Self? {
        guard let timeout, timeout.isFinite, timeout >= 0,
              let sourceBefore, sourceBefore == sourceAfter else { return nil }
        return Self(timeoutSeconds: timeout, source: sourceBefore)
    }
}

struct AssertionReadings {
    let blockers: [Blocker]
    let reasons: [String]
}
