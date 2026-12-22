//
//  ClosedLidTests.swift
//  Dream Of SpringTests
//
import Foundation
import Testing
@testable import Dream_Of_Spring

@MainActor
struct ClosedLidTests {
    private func defaults() -> UserDefaults { MemoryDefaults() }

    private func inputs() -> EnforcerReadings {
        EnforcerReadings(idleSeconds: 1000, settings: PowerSettings(timeoutSeconds: 60, source: "AC Power"),
            blockers: [Blocker(pid: 123, identifier: .bundleID("backup"), displayName: "Backup", reason: "Backing up")],
            battery: BatteryState(percentage: 80, isOnBatteryPower: false), humanInputCount: 1, lidState: .open)
    }

    private func enforcer(_ sensors: TestSensors, controller: ClosedLidController? = nil) -> SleepEnforcer {
        let store = defaults()
        return SleepEnforcer(whitelist: Whitelist(defaults: store), batteryPreferences: BatteryPreferences(defaults: store),
            closedLidPreferences: ClosedLidPreferences(defaults: store), closedLidController: controller,
            startAutomatically: false, uptime: { sensors.uptime }, readInputs: { sensors.inputs },
            requestSleep: { sensors.sleepCalls += 1; return true })
    }

    @Test func timerRenewsWithoutAppsAndReleasesAtDeadline() {
        var requests: [Double] = []
        let controller = ClosedLidController(disabled: false, transport: { seconds, onBattery, _, _, reply in
            requests.append(seconds)
            if seconds > 0 { #expect(onBattery) }
            reply(true, "")
        })
        let sensors = TestSensors(inputs())
        sensors.inputs.blockers = []
        sensors.inputs.assertionsAvailable = false
        sensors.inputs.battery = BatteryState(percentage: 80, isOnBatteryPower: true)
        let app = enforcer(sensors, controller: controller)
        app.keepAwake(minutes: 1)
        #expect(app.nextPollSeconds == ClosedLidService.pollSeconds)
        #expect(controller.isActive)
        sensors.inputs.lidState = .closed
        sensors.uptime = 2
        app.tick()
        sensors.uptime = 59.5
        app.tick()
        #expect(app.nextPollSeconds == 0.5)
        sensors.uptime = 60
        app.tick()
        #expect(requests == [10, 10, 0.5, 0])
        #expect(!controller.isActive)
        #expect(app.keepAwakeRemaining == nil)
        #expect(app.nextPollSeconds == 30)
        #expect(sensors.sleepCalls == 0)
    }

    @Test func timerVetoesOrdinarySleepAndRestartsFromSelection() {
        let sensors = TestSensors(inputs())
        let app = enforcer(sensors)
        app.keepAwake(minutes: 2)
        sensors.uptime = 100
        app.keepAwake(minutes: 1)
        app.keepAwake(minutes: 0)
        app.keepAwake(minutes: 1441)
        #expect(app.keepAwakeRemaining == 60)
        sensors.uptime = 120
        app.tick()
        #expect(sensors.sleepCalls == 0)
        sensors.uptime = 160
        app.tick()
        #expect(sensors.sleepCalls == 1)
    }

    @Test func cancellationPreservesIndependentPermissionAndSleepNowEndsTimer() {
        let sensors = TestSensors(inputs())
        let app = enforcer(sensors)
        app.closedLidPreferences.set(ClosedLidPermission(), for: .bundleID("backup"))
        app.keepAwake(minutes: 5)
        app.cancelKeepAwake()
        #expect(app.keepAwakeRemaining == nil)
        #expect(app.closedLidLeaseSeconds == 10)
        app.keepAwake(minutes: 5)
        app.sleepNow()
        #expect(sensors.sleepCalls == 1)
        app.prepareForSleep()
        app.didWake()
        #expect(app.keepAwakeRemaining == nil)
        #expect(app.closedLidLeaseSeconds == 0)
    }

    @Test func timerRespectsSensorAndBatteryLimits() {
        let sensors = TestSensors(inputs())
        sensors.inputs.idleSeconds = 55
        sensors.inputs.battery = BatteryState(percentage: 5, isOnBatteryPower: true)
        let app = enforcer(sensors)
        sensors.inputs.lidState = .unavailable
        app.keepAwake(minutes: 5)
        #expect(app.closedLidLeaseSeconds == 0)
        sensors.inputs.lidState = .closed
        app.tick()
        #expect(app.closedLidLeaseSeconds == 5)
        sensors.uptime = 5
        app.tick()
        #expect(app.keepAwakeRemaining == nil)
        #expect(app.closedLidLeaseSeconds == 0)
        #expect(sensors.sleepCalls == 1)
    }

    @Test func permissionsPersistWithoutUpgradingExistingWhitelistEntries() {
        let store = defaults()
        let id = AppIdentifier.bundleID("backup")
        Whitelist(defaults: store).setPolicy(.alwaysAllow, for: id)
        let preferences = ClosedLidPreferences(defaults: store)
        #expect(preferences.permission(for: [id]) == nil)
        preferences.set(ClosedLidPermission(), for: id)
        #expect(ClosedLidPreferences(defaults: store).permission(for: [id])?.onlyOnExternalPower == true)
        preferences.set(ClosedLidPermission(onlyOnExternalPower: false), for: id)
        #expect(ClosedLidPreferences(defaults: store).permission(for: [id])?.onlyOnExternalPower == false)
        preferences.set(nil, for: id)
        #expect(ClosedLidPreferences(defaults: store).permissions.isEmpty)
        #expect(Whitelist(defaults: store).policy(for: id) == .alwaysAllow)
    }

    private let tool = Blocker(pid: 1, identifier: .executablePath("/usr/bin/caffeinate"), displayName: "caffeinate",
                               reason: "Working", participatesInEnforcement: false)

    @Test(arguments: [false, true])
    func allowUpToLimitsClosedLidProtection(isApp: Bool) {
        let sensors = TestSensors(inputs())
        let blocker = isApp ? sensors.inputs.blockers[0] : tool
        sensors.inputs.blockers = [blocker]
        sensors.inputs.idleSeconds = 914
        let app = enforcer(sensors)
        app.closedLidPreferences.set(ClosedLidPermission(), for: blocker.identifier)
        app.whitelist.setPolicy(.allowUpTo(seconds: 900), for: blocker.identifier)
        app.tick()
        #expect(app.closedLidLeaseSeconds == 10)
        #expect(app.status(for: blocker) == .keepingAwake(remainingSeconds: 1, reason: .closedLid))
        sensors.inputs.idleSeconds = 915
        app.tick()
        #expect(app.closedLidLeaseSeconds == 0)
        #expect(app.status(for: blocker) == .overridden)
        sensors.inputs.idleSeconds = 0
        app.tick()
        #expect(app.closedLidLeaseSeconds == 10)
        sensors.inputs.idleSeconds = nil
        app.tick()
        #expect(app.closedLidLeaseSeconds == 0, "A limit can’t be kept without an idle time")
        app.whitelist.setPolicy(isApp ? .alwaysAllow : nil, for: blocker.identifier)
        app.tick()
        #expect(app.closedLidLeaseSeconds == 10)
    }

    /// The limit applies with the lid open too, on external power or battery.
    @Test(arguments: [false, true])
    func timeLimitOfAStandaloneProgramForcesSleepWithTheLidOpen(onBattery: Bool) {
        let sensors = TestSensors(inputs())
        sensors.inputs.blockers = [tool]
        sensors.inputs.battery = BatteryState(percentage: 80, isOnBatteryPower: onBattery)
        let app = enforcer(sensors)
        app.batteryPreferences.isEnabled = false
        app.closedLidPreferences.set(ClosedLidPermission(), for: tool.identifier)
        app.whitelist.setPolicy(.allowUpTo(seconds: 3600), for: tool.identifier)
        for (time, sleeps) in [(0.0, 0), (130, 0), (3614, 0), (3615, 1)] {
            sensors.uptime = time
            sensors.inputs.idleSeconds = time
            app.tick()
            #expect(sensors.sleepCalls == sleeps, "at \(time)")
        }
    }

    @Test func timeLimitNeedsThePermissionAndNeverPostponesSleep() {
        let sensors = TestSensors(inputs())
        sensors.inputs.battery = BatteryState(percentage: 80, isOnBatteryPower: true)
        sensors.inputs.blockers = [tool]
        let app = enforcer(sensors)
        app.whitelist.setPolicy(.allowUpTo(seconds: 3600), for: tool.identifier)
        app.tick()
        #expect(app.sleepDeadlineSeconds == nil, "Older versions saved limits that had no effect")
        app.closedLidPreferences.set(ClosedLidPermission(), for: tool.identifier)
        #expect(app.sleepDeadlineSeconds == 3615)
        #expect(app.nonAlwaysAllowedBlockers == [tool])
        // Not protected on battery, so the other app's shorter deadline applies.
        sensors.inputs.idleSeconds = 10
        sensors.inputs.blockers.append(Blocker(pid: 2, identifier: .bundleID("app"), displayName: "App", reason: "Video"))
        app.tick()
        #expect(app.sleepDeadlineSeconds == 75)
        #expect(app.status(for: tool) == .keepingAwake(remainingSeconds: 65, reason: .allowedUpTo))
        // An app that may always keep the Mac awake still can.
        app.whitelist.setPolicy(.alwaysAllow, for: .bundleID("app"))
        #expect(app.sleepDeadlineSeconds == .infinity)
    }

    @Test func onlyPermittedActiveSystemAssertionsQualify() {
        let sensors = TestSensors(inputs())
        let app = enforcer(sensors)
        app.tick()
        #expect(app.closedLidLeaseSeconds == 0)
        app.closedLidPreferences.set(ClosedLidPermission(), for: .bundleID("backup"))
        app.tick()
        #expect(app.closedLidLeaseSeconds == 10)
        sensors.uptime = 120
        app.tick()
        #expect(sensors.sleepCalls == 0, "Permission also vetoes ordinary forced sleep while work is protected")
        for type in ["PreventUserIdleDisplaySleep", "NoDisplaySleepAssertion", "PreventSystemSleep", "UserIsActive"] {
            sensors.inputs.blockers[0].assertionType = type
            app.tick()
            #expect(app.closedLidLeaseSeconds == 0)
        }
        sensors.inputs.blockers[0].assertionType = "NoIdleSleepAssertion"
        app.tick()
        #expect(app.closedLidLeaseSeconds == 10)
        sensors.inputs.blockers = []
        app.tick()
        #expect(app.closedLidLeaseSeconds == 0, "A saved permission alone never prevents sleep")
    }

    @Test func aliasesAndExecutablePathsHaveExplicitPermissions() {
        let sensors = TestSensors(inputs())
        sensors.inputs.blockers[0].alternateIdentifiers = [.bundleID("backup.helper")]
        let app = enforcer(sensors)
        app.closedLidPreferences.set(ClosedLidPermission(), for: .bundleID("backup.helper"))
        app.tick()
        #expect(app.closedLidLeaseSeconds == 10)
        sensors.inputs.blockers = [Blocker(pid: 456, identifier: .executablePath("/usr/local/bin/job"), displayName: "job", reason: "Working")]
        app.closedLidPreferences.set(ClosedLidPermission(), for: .executablePath("/opt/bin/job"))
        app.tick()
        #expect(app.closedLidLeaseSeconds == 0, "A same-name executable elsewhere does not inherit permission")
        app.closedLidPreferences.set(ClosedLidPermission(), for: .executablePath("/usr/local/bin/job"))
        app.tick()
        #expect(app.closedLidLeaseSeconds == 10)
    }

    @Test func powerAndMissingReadingsReleaseProtection() {
        let sensors = TestSensors(inputs())
        let app = enforcer(sensors)
        app.closedLidPreferences.set(ClosedLidPermission(), for: .bundleID("backup"))
        app.tick()
        #expect(app.closedLidLeaseSeconds == 10)
        sensors.inputs.battery = BatteryState(percentage: 80, isOnBatteryPower: true)
        sensors.uptime = 16 // Past the grace for a loose plug.
        app.tick()
        #expect(app.closedLidLeaseSeconds == 0)
        app.closedLidPreferences.set(ClosedLidPermission(onlyOnExternalPower: false), for: .bundleID("backup"))
        app.tick()
        #expect(app.closedLidLeaseSeconds == 10)
        sensors.inputs.assertionsAvailable = false
        app.tick()
        #expect(app.closedLidLeaseSeconds == 0)
        sensors.inputs.assertionsAvailable = true
        sensors.inputs.lidState = .unavailable
        app.tick()
        #expect(app.closedLidLeaseSeconds == 0)
        sensors.inputs.lidState = .closed
        sensors.inputs.battery = nil
        app.tick()
        #expect(app.closedLidLeaseSeconds == 0)
    }

    @Test func batteryDeadlineReleasesBeforeSleepEvenDuringCooldown() {
        var requests: [Double] = []
        let controller = ClosedLidController(disabled: false, transport: { seconds, _, _, _, reply in
            requests.append(seconds)
            reply(true, "")
        })
        let sensors = TestSensors(inputs())
        sensors.inputs.idleSeconds = 55
        sensors.inputs.battery = BatteryState(percentage: 5, isOnBatteryPower: true)
        let app = enforcer(sensors, controller: controller)
        app.closedLidPreferences.set(ClosedLidPermission(onlyOnExternalPower: false), for: .bundleID("backup"))
        app.pause(for: nil)
        app.tick()
        #expect(requests == [5])
        #expect(app.effectiveSleepRemainingSeconds == 5)
        sensors.uptime = 5
        app.tick()
        #expect(requests.last == 0)
        #expect(!controller.isActive)
        #expect(sensors.sleepCalls == 1)
        sensors.uptime = 6
        app.tick()
        #expect(app.closedLidLeaseSeconds == 0)
        #expect(!controller.isActive)
        #expect(sensors.sleepCalls == 1, "Actuator cooldown must never restore lid protection")
    }

    @Test func sleepWaitsForHelperReleaseAndDoesNotRearmOnBackgroundWake() {
        var replies: [ClosedLidController.Reply] = []
        var requests: [Double] = []
        let controller = ClosedLidController(disabled: false, transport: { seconds, _, _, _, reply in
            requests.append(seconds)
            replies.append(reply)
        })
        let sensors = TestSensors(inputs())
        let app = enforcer(sensors, controller: controller)
        app.closedLidPreferences.set(ClosedLidPermission(), for: .bundleID("backup"))
        app.tick()
        #expect(requests == [10])
        app.sleepNow()
        #expect(sensors.sleepCalls == 0)
        replies.removeFirst()(true, "")
        #expect(requests == [10, 0])
        #expect(sensors.sleepCalls == 0)
        replies.removeFirst()(true, "")
        #expect(sensors.sleepCalls == 1)
        app.prepareForSleep()
        app.didWake()
        #expect(app.closedLidLeaseSeconds == 0)
        sensors.inputs.humanInputCount = 2
        app.tick()
        #expect(app.closedLidLeaseSeconds == 10)
        replies.removeFirst()(true, "")
        controller.update(seconds: 0, protectBattery: true, reserve: 20)
        replies.removeFirst()(true, "")
    }

    @Test func failedRestorationDoesNotRaceSleepActuator() {
        let controller = ClosedLidController(disabled: false, transport: { seconds, _, _, _, reply in
            reply(seconds > 0, seconds == 0 ? "Restoration failed" : "")
        })
        let sensors = TestSensors(inputs())
        let app = enforcer(sensors, controller: controller)
        app.closedLidPreferences.set(ClosedLidPermission(), for: .bundleID("backup"))
        app.tick()
        app.sleepNow()
        #expect(sensors.sleepCalls == 0)
        #expect(app.sleepFailure?.contains("Sleep wasn’t requested") == true)
        #expect(app.closedLidSuspended)
    }

    @Test func inputDuringRestorationCancelsAutomaticSleep() {
        var replies: [ClosedLidController.Reply] = []
        let controller = ClosedLidController(disabled: false, transport: { _, _, _, _, reply in replies.append(reply) })
        let sensors = TestSensors(inputs())
        sensors.inputs.idleSeconds = 59
        sensors.inputs.battery = BatteryState(percentage: 5, isOnBatteryPower: true)
        let app = enforcer(sensors, controller: controller)
        app.closedLidPreferences.set(ClosedLidPermission(onlyOnExternalPower: false), for: .bundleID("backup"))
        app.tick()
        replies.removeFirst()(true, "")
        sensors.uptime = 1
        app.tick()
        #expect(sensors.sleepCalls == 0)
        sensors.inputs.humanInputCount = 2
        sensors.inputs.idleSeconds = 0
        app.tick()
        replies.removeFirst()(true, "")
        #expect(sensors.sleepCalls == 0)
    }

    @Test func additionalStandaloneRowsDoNotBroadenForcedSleep() {
        let sensors = TestSensors(inputs())
        sensors.inputs.blockers[0].participatesInEnforcement = false
        let app = enforcer(sensors)
        app.tick()
        sensors.uptime = 120
        app.tick()
        #expect(app.sleepDeadlineSeconds == nil)
        #expect(sensors.sleepCalls == 0)
    }
}

nonisolated private final class LeaseFixture {
    var disabled: Bool? = false
    var journaled = false
    var writes: [Bool] = []
    var failRestore = false
    var failJournal = false
    /// The file was written, but saving it couldn't be confirmed.
    var failJournalSync = false
    func makeLease(recovering: Bool = false) -> ClosedLidLease {
        ClosedLidLease(recovering: recovering, readDisabled: { self.disabled }, writeDisabled: {
            self.writes.append($0)
            if !$0 && self.failRestore { return false }
            self.disabled = $0
            return true
        }, journal: {
            if self.failJournal { return false }
            self.journaled = $0
            return !($0 && self.failJournalSync)
        })
    }
}

struct ClosedLidLeaseTests {
    @Test func queuedRequestsCannotExtendTheOriginalDeadline() {
        #expect(ClosedLidLease.remainingDuration(seconds: 1, receivedAt: 10, now: 12, batteryRemaining: nil) == 0)
        #expect(ClosedLidLease.remainingDuration(seconds: 4, receivedAt: 10, now: 12, batteryRemaining: nil) == 2)
        #expect(ClosedLidLease.remainingDuration(seconds: 100, receivedAt: 10, now: 12, batteryRemaining: nil) == 8)
        #expect(ClosedLidLease.remainingDuration(seconds: 10, receivedAt: 10, now: 12, batteryRemaining: 3) == 3)
    }

    @Test func expiredDuringInitialReadNeverDisablesSleep() {
        let fixture = LeaseFixture()
        let lease = fixture.makeLease()
        #expect(!lease.renew(seconds: 0.5, now: 0, permitted: true, clock: { 2 }))
        #expect(fixture.writes.isEmpty)
        #expect(!fixture.journaled)
        #expect(!lease.ownsOverride)
    }

    @Test func expiredDuringWriteRestoresSleepBeforeReply() {
        let fixture = LeaseFixture()
        let lease = fixture.makeLease()
        let clock: () -> TimeInterval = { fixture.disabled == true ? 2 : 0 }
        #expect(!lease.renew(seconds: 0.5, now: 0, permitted: true, clock: clock))
        #expect(fixture.writes == [true, false])
        #expect(!fixture.journaled)
        #expect(!lease.ownsOverride)
    }

    @Test func leaseExpiresWithoutClientAndRenewalsDoNotRewriteSettings() {
        let fixture = LeaseFixture()
        let lease = fixture.makeLease()
        #expect(lease.renew(seconds: 1000, now: 0, permitted: true))
        #expect(lease.expiresAt == 10)
        #expect(fixture.journaled)
        #expect(lease.renew(seconds: 10, now: 2, permitted: true))
        #expect(fixture.writes == [true])
        #expect(lease.expire(now: 11, permitted: true))
        #expect(fixture.disabled == true)
        #expect(lease.expire(now: 12, permitted: true))
        #expect(fixture.disabled == false)
        #expect(!fixture.journaled)
    }

    @Test func recoveryAndFailedRestorationRetainJournalUntilSuccess() {
        let fixture = LeaseFixture()
        fixture.disabled = true
        fixture.journaled = true
        fixture.failRestore = true
        let lease = fixture.makeLease(recovering: true)
        #expect(!lease.release())
        #expect(lease.ownsOverride)
        #expect(fixture.journaled)
        fixture.failRestore = false
        #expect(lease.expire(now: 1, permitted: false))
        #expect(fixture.disabled == false)
        #expect(!fixture.journaled)
    }

    @Test func restorationFailureTakesPriorityOverTheTrigger() {
        let fixture = LeaseFixture()
        let lease = fixture.makeLease()
        #expect(lease.renew(seconds: 10, now: 0, permitted: true))
        fixture.disabled = nil
        fixture.failRestore = true
        #expect(!lease.renew(seconds: 10, now: 2, permitted: true))
        #expect(lease.error.contains("restore normal sleep"))
        #expect(lease.ownsOverride)
    }

    @Test func failedRestorationCannotBeBypassedByRenewal() {
        let fixture = LeaseFixture()
        let lease = fixture.makeLease()
        #expect(lease.renew(seconds: 10, now: 0, permitted: true))
        fixture.failRestore = true
        #expect(!lease.release())
        #expect(!lease.renew(seconds: 10, now: 2, permitted: true))
        #expect(lease.expiresAt == 0)
        fixture.failRestore = false
        #expect(lease.expire(now: 3, permitted: true))
        #expect(fixture.disabled == false)
        #expect(!fixture.journaled)
    }

    @Test func journalRetryLeavesNewExternalOverrideAlone() {
        let fixture = LeaseFixture()
        let lease = fixture.makeLease()
        #expect(lease.renew(seconds: 10, now: 0, permitted: true))
        fixture.failJournal = true
        #expect(!lease.release())
        #expect(fixture.disabled == false)
        fixture.disabled = true // Another app took over after restoration.
        #expect(!lease.expire(now: 1, permitted: true))
        fixture.failJournal = false
        #expect(!lease.renew(seconds: 10, now: 2, permitted: true))
        #expect(!fixture.journaled)
        #expect(fixture.disabled == true)
        #expect(fixture.writes == [true, false])
        #expect(!lease.ownsOverride)
    }

    @Test func rejectedRenewalsNeverAcknowledgeProtection() {
        let fixture = LeaseFixture()
        let lease = fixture.makeLease()
        #expect(lease.renew(seconds: 10, now: 0, permitted: true))
        #expect(!lease.renew(seconds: 10, now: 1, permitted: false))
        #expect(!lease.renew(seconds: .nan, now: 2, permitted: true))
        #expect(!lease.renew(seconds: 10, now: .infinity, permitted: true))
        #expect(fixture.disabled == false)
        #expect(!lease.ownsOverride)
        #expect(!lease.error.isEmpty)
        #expect(lease.release())
        #expect(lease.error.isEmpty)
    }

    @Test func anotherUtilityUnknownSettingsAndJournalFailureNeverEnableOverride() {
        for initial: Bool? in [true, nil] {
            let fixture = LeaseFixture()
            fixture.disabled = initial
            #expect(!fixture.makeLease().renew(seconds: 10, now: 0, permitted: true))
            #expect(fixture.writes.isEmpty)
        }
        let fixture = LeaseFixture()
        fixture.failJournal = true
        #expect(!fixture.makeLease().renew(seconds: 10, now: 0, permitted: true))
        #expect(fixture.writes.isEmpty)
    }

    /// Regression: a file left behind makes the next helper turn off an
    /// override that belongs to another utility.
    @Test func unconfirmedJournalIsRemovedWithoutTouchingTheSetting() {
        let fixture = LeaseFixture()
        fixture.failJournalSync = true
        let lease = fixture.makeLease()
        #expect(!lease.renew(seconds: 10, now: 0, permitted: true))
        #expect(!fixture.journaled)
        #expect(!lease.ownsOverride)
        #expect(lease.error.contains("save the settings"))
        #expect(fixture.writes.isEmpty)
    }

    @Test func failedRestorationsAreCountedUntilOneSucceeds() {
        let fixture = LeaseFixture()
        let lease = fixture.makeLease()
        #expect(lease.renew(seconds: 10, now: 0, permitted: true))
        fixture.failRestore = true
        for _ in 0..<3 { lease.expire(now: 20, permitted: true) }
        #expect(lease.failedRestorations == 3)
        fixture.failRestore = false
        fixture.failJournal = true
        #expect(!lease.expire(now: 21, permitted: true))
        #expect(lease.failedRestorations == 0, "Sleep is restored; restarting for the journal would repeat the write")
        #expect(lease.ownsOverride)
    }

    @Test func batteryOrPowerVetoReleasesWithoutWaitingForExpiry() {
        let fixture = LeaseFixture()
        let lease = fixture.makeLease()
        #expect(lease.renew(seconds: 10, now: 0, permitted: true))
        #expect(lease.expire(now: 1, permitted: false))
        #expect(fixture.disabled == false)
        #expect(!lease.ownsOverride)
    }
}
