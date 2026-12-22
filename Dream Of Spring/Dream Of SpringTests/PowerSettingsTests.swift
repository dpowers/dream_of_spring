//
//  PowerSettingsTests.swift
//  Dream Of SpringTests
//
import Foundation
import Testing
@testable import Dream_Of_Spring

struct PowerSettingsTests {
    /// Reads only; the value depends on this Mac.
    @Test func kernelSleepFlagIsAlwaysReadable() {
        #expect(PowerSafetyReadings.sleepDisabled() != nil)
    }

    @Test func activeTimerHandlesAnnotationsAndRejectsInvalidValues() {
        #expect(PowerInfo.systemSleepTimeoutSeconds(" displaysleep 5\r\n sleep\t10 (sleep prevented by powerd)") == 600)
        #expect(PowerInfo.systemSleepTimeoutSeconds(" sleep 0") == 0)
        #expect(PowerInfo.systemSleepTimeoutSeconds(" sleep -1") == nil)
        #expect(PowerInfo.systemSleepTimeoutSeconds(" sleep \(Int.max)") == nil)
        #expect(PowerInfo.systemSleepTimeoutSeconds("System-wide power settings:\n SleepDisabled\t1") == nil)
    }

    @Test func confirmedLidLeaseUsesOnlyTheCurrentPowerProfile() {
        let custom = "Battery Power:\n sleep 3\nAC Power:\n sleep 0\n"
        #expect(PowerInfo.systemSleepTimeoutSeconds(custom, customSource: "Battery Power") == 180)
        #expect(PowerInfo.systemSleepTimeoutSeconds(custom, customSource: "AC Power") == 0)
        #expect(PowerInfo.systemSleepTimeoutSeconds(custom, customSource: "UPS Power") == nil)
        #expect(PowerInfo.systemSleepTimeoutSeconds("AC Power:\n sleep 5", customSource: "Battery Power") == nil)
    }

    @Test func wholePercentagesRespectExactReserveThresholds() throws {
        let reading = try #require(BatteryState.validated(currentCapacity: 28, maxCapacity: 100, isOnBatteryPower: true))
        #expect(reading.percentage == 28)
        #expect(reading.idleLimitSeconds(reserve: 28) == 600)
        #expect(reading.idleLimitSeconds(reserve: 18) == 1800)
    }

    @Test func changingPowerSourcesInvalidatesTimeout() {
        #expect(PowerSettings.validated(timeout: 60, sourceBefore: "Battery Power", sourceAfter: "AC Power") == nil)
        #expect(PowerSettings.validated(timeout: 60, sourceBefore: nil, sourceAfter: nil) == nil)
        #expect(PowerSettings.validated(timeout: nil, sourceBefore: "AC Power", sourceAfter: "AC Power") == nil)
        #expect(PowerSettings.validated(timeout: -1, sourceBefore: "AC Power", sourceAfter: "AC Power") == nil)
    }
    @Test @MainActor func failedReadCannotEnforceOldTimeoutAndRecovers() {
        let sensors = TestSensors(EnforcerReadings(idleSeconds: 0,
            settings: PowerSettings(timeoutSeconds: 600, source: "Battery Power"),
            blockers: [Blocker(pid: 1, identifier: .bundleID("example"), displayName: "Example", reason: "Playback")]))
        let wl = Whitelist(defaults: MemoryDefaults())
        let enforcer = SleepEnforcer(whitelist: wl, batteryPreferences: .isolated(),
            closedLidPreferences: .isolated(), startAutomatically: false,
            uptime: { sensors.uptime }, readInputs: { sensors.inputs }, requestSleep: { sensors.sleepCalls += 1; return true })
        enforcer.tick()
        #expect(enforcer.configuredTimeoutSeconds == 600)
        sensors.uptime = 120
        sensors.inputs.idleSeconds = 700
        sensors.inputs.settings = nil
        enforcer.tick()
        #expect(sensors.sleepCalls == 0)
        #expect(!enforcer.hasValidSettings)
        #expect(enforcer.powerSource.isEmpty)
        sensors.inputs.settings = PowerSettings(timeoutSeconds: 0, source: "AC Power")
        enforcer.tick()
        #expect(enforcer.hasValidSettings)
        #expect(sensors.sleepCalls == 0)
        sensors.inputs.settings = PowerSettings(timeoutSeconds: 600, source: "AC Power")
        enforcer.tick()
        #expect(sensors.sleepCalls == 1)
    }
}
