//
//  ClosedLidSleepMonitorTests.swift
//  Dream Of SpringTests
//
import Foundation
import Testing
@testable import Dream_Of_Spring

/// Regression: macOS doesn't check the lid again when sleep is re-enabled, so
/// a Mac whose protection ended with the lid closed kept running.
struct ClosedLidSleepMonitorTests {
    private struct Fixture {
        var monitor = ClosedLidSleepMonitor()
        var lid = LidState.closed
        var causesSleep: Bool? = true
        var externalDisplay: Bool? = false
        var anotherAppAsks = true

        /// Returns whether sleep is due, for a Mac nobody is using.
        mutating func check(at now: TimeInterval, held: Bool = false, wanted: Bool = false) -> Bool {
            monitor.update(overrideHeld: held, protectionWanted: wanted || held, lid: lid,
                           closingCausesSleep: causesSleep, externalDisplay: externalDisplay,
                           anotherAppAsks: anotherAppAsks, now: now)
            return monitor.isDue(now: now, idleSeconds: 600)
        }
    }

    @Test func sleepIsDueAfterProtectionEndsWithTheLidClosed() {
        var fixture = Fixture()
        for (now, held, expected) in [(0.0, true, false), (2, true, false), (4, false, false),
                                      (16.9, false, false), (17, false, true), (47, false, true)] {
            let result = fixture.check(at: now, held: held)
            #expect(result == expected, "at \(now)")
        }
    }

    @Test func renewedProtectionStartsTheWaitAgain() {
        var fixture = Fixture()
        _ = fixture.check(at: 0, held: true)
        _ = fixture.check(at: 14)
        _ = fixture.check(at: 15, held: true)
        let early = fixture.check(at: 29)
        let due = fixture.check(at: 30)
        #expect(!early)
        #expect(due)
    }

    @Test func lidClosedWhileProtectionWasEndingStillCounts() {
        var fixture = Fixture()
        fixture.lid = .open
        _ = fixture.check(at: 0, held: true)
        fixture.lid = .closed
        let early = fixture.check(at: 2)
        let due = fixture.check(at: 17)
        #expect(!early)
        #expect(due)
    }

    /// A helper that stops responding must not end protection someone wants.
    @Test func neverDueWhileProtectionIsStillWanted() {
        var fixture = Fixture()
        _ = fixture.check(at: 0, held: true)
        for now in stride(from: 2.0, through: 300, by: 2) {
            let result = fixture.check(at: now, wanted: true)
            #expect(!result)
        }
        let due = fixture.check(at: 320)
        #expect(due)
    }

    /// Dark wakes and other keep-awake utilities also run with the lid closed.
    @Test func neverDueUnlessOurOwnOverrideWasHeld() {
        var fixture = Fixture()
        for now in stride(from: 0.0, through: 600, by: 30) {
            let result = fixture.check(at: now, wanted: now < 300)
            #expect(!result)
        }
        #expect(fixture.monitor.dueAt == nil)
    }

    enum Change: CaseIterable { case lidOpened, lidUnreadable, displayAttached, displaysUnreadable, closedLidAllowed, policyUnreadable }

    @Test(arguments: Change.allCases)
    func anyChangeThatMacOSHandlesEndsTheWait(_ change: Change) {
        var fixture = Fixture()
        _ = fixture.check(at: 0, held: true)
        _ = fixture.check(at: 2)
        let original = fixture
        switch change {
        case .lidOpened: fixture.lid = .open
        case .lidUnreadable: fixture.lid = .unavailable
        case .displayAttached: fixture.externalDisplay = true
        case .displaysUnreadable: fixture.externalDisplay = nil
        case .closedLidAllowed: fixture.causesSleep = false
        case .policyUnreadable: fixture.causesSleep = nil
        }
        let changed = fixture.check(at: 20)
        #expect(!changed)
        // Undoing the change must not revive the old request.
        fixture.lid = original.lid
        fixture.causesSleep = original.causesSleep
        fixture.externalDisplay = original.externalDisplay
        let later = fixture.check(at: 60)
        #expect(!later)
    }

    /// macOS's own answer isn't updated when a display is connected or
    /// disconnected while the lid is closed.
    @Test func displayChangesCountEvenWhenMacOSAnswerIsStale() {
        var docked = Fixture()
        _ = docked.check(at: 0, held: true)
        docked.externalDisplay = true
        _ = docked.check(at: 2, held: true)
        let inUse = docked.check(at: 60)
        #expect(!inUse)

        var undocked = Fixture()
        undocked.causesSleep = false
        undocked.externalDisplay = true
        _ = undocked.check(at: 0, held: true)
        undocked.externalDisplay = false
        _ = undocked.check(at: 2, held: true)
        let inBag = undocked.check(at: 17)
        #expect(inBag)

        var otherUtility = Fixture()
        otherUtility.causesSleep = false
        _ = otherUtility.check(at: 0, held: true)
        let allowed = otherUtility.check(at: 60)
        #expect(!allowed, "Without a display, another utility must be allowing closed-lid use")
    }

    /// Regression: the answer also stays “no” after a utility such as
    /// Amphetamine has finished, so the Mac kept running in a bag.
    @Test func finishedUtilityNoLongerExplainsMacOSAnswer() {
        var fixture = Fixture()
        fixture.causesSleep = false
        _ = fixture.check(at: 0, held: true)
        fixture.anotherAppAsks = false
        _ = fixture.check(at: 2, held: true)
        let early = fixture.check(at: 16)
        let due = fixture.check(at: 17)
        #expect(!early)
        #expect(due)
    }

    @Test func recentOrUnknownInputPostponesSleep() {
        var fixture = Fixture()
        _ = fixture.check(at: 0, held: true)
        _ = fixture.check(at: 20)
        #expect(!fixture.monitor.isDue(now: 20, idleSeconds: 3))
        #expect(!fixture.monitor.isDue(now: 20, idleSeconds: nil))
        #expect(fixture.monitor.isDue(now: 20, idleSeconds: 15))
    }
}

@MainActor
struct ClosedLidFollowUpTests {
    private func makeEnforcer(_ sensors: TestSensors) -> SleepEnforcer {
        let controller = ClosedLidController(disabled: false, transport: { _, _, _, _, reply in reply(true, "") })
        return SleepEnforcer(whitelist: Whitelist(defaults: MemoryDefaults()), batteryPreferences: .isolated(),
            closedLidPreferences: .isolated(), closedLidController: controller, startAutomatically: false,
            uptime: { sensors.uptime }, readInputs: { sensors.inputs },
            requestSleep: { sensors.sleepCalls += 1; return true }, restartIdleTimer: { sensors.idleTimerRestarts += 1 })
    }

    @Test func onlyAppsExplainWhyMacOSAllowsTheClosedLid() {
        for (isApp, readable, expected) in [(true, true, 0), (false, true, 1), (false, false, 0)] {
            let sensors = closedLid()
            sensors.inputs.closingLidCausesSleep = false
            sensors.inputs.assertionsAvailable = readable
            sensors.inputs.blockers = [Blocker(pid: 1, identifier: isApp ? .bundleID("utility") : .executablePath("/usr/bin/caffeinate"),
                displayName: "Utility", reason: "Session", participatesInEnforcement: isApp)]
            let enforcer = makeEnforcer(sensors)
            enforcer.keepAwake(minutes: 1)
            for time in [60.0, 75] {
                sensors.uptime = time
                enforcer.tick()
            }
            #expect(sensors.sleepCalls == expected)
        }
    }

    private func closedLid() -> TestSensors {
        TestSensors(EnforcerReadings(idleSeconds: 600, settings: PowerSettings(timeoutSeconds: 0, source: "AC Power"),
            blockers: [], battery: BatteryState(percentage: 80, isOnBatteryPower: false), humanInputCount: 1,
            lidState: .closed, closingLidCausesSleep: true, externalDisplayOnline: false))
    }

    @Test func expiredTimerSleepsTheClosedMacEvenWhenPausedOrSetToNever() {
        let sensors = closedLid()
        let enforcer = makeEnforcer(sensors)
        enforcer.pause(for: nil)
        enforcer.keepAwake(minutes: 1)
        sensors.uptime = 60
        enforcer.tick()
        #expect(!enforcer.closedLidController.isActive)
        #expect(sensors.sleepCalls == 0)
        #expect(enforcer.nextPollSeconds == 15)
        sensors.uptime = 75
        enforcer.tick()
        #expect(sensors.sleepCalls == 1)
        sensors.uptime = 105
        enforcer.tick()
        #expect(sensors.sleepCalls == 1, "The retry cooldown applies")
        enforcer.prepareForSleep()
        enforcer.didWake()
        sensors.uptime = 300
        enforcer.tick()
        #expect(sensors.sleepCalls == 1, "After sleeping, the lid is up to macOS")
    }

    @Test func unpluggingAnAppLimitedToExternalPowerSleepsTheClosedMac() {
        let sensors = closedLid()
        let app = AppIdentifier.bundleID("backup")
        sensors.inputs.blockers = [Blocker(pid: 1, identifier: app, displayName: "Backup", reason: "Working")]
        let enforcer = makeEnforcer(sensors)
        enforcer.whitelist.setPolicy(.alwaysAllow, for: app)
        enforcer.closedLidPreferences.set(ClosedLidPermission(), for: app)
        enforcer.tick()
        #expect(enforcer.closedLidController.isActive)
        sensors.uptime = 100
        enforcer.tick()
        #expect(sensors.sleepCalls == 0)
        sensors.inputs.battery = BatteryState(percentage: 80, isOnBatteryPower: true)
        sensors.uptime = 102
        enforcer.tick()
        #expect(enforcer.closedLidController.isActive)
        sensors.uptime = 115
        enforcer.tick()
        #expect(!enforcer.closedLidController.isActive)
        #expect(sensors.sleepCalls == 0)
        sensors.uptime = 130
        enforcer.tick()
        #expect(sensors.sleepCalls == 1)
    }

    /// Paused or set to Never, only the closed lid leads to sleep.
    @Test func reachingATimeLimitSleepsTheClosedMacAndStaysReleased() {
        let sensors = closedLid()
        let program = AppIdentifier.executablePath("/usr/bin/caffeinate")
        sensors.inputs.blockers = [Blocker(pid: 1, identifier: program, displayName: "caffeinate", reason: "Working",
                                           participatesInEnforcement: false)]
        let enforcer = makeEnforcer(sensors)
        enforcer.closedLidPreferences.set(ClosedLidPermission(), for: program)
        enforcer.whitelist.setPolicy(.allowUpTo(seconds: 900), for: program)
        for (time, active, sleeps) in [(0.0, true, 0), (314, true, 0), (315, false, 0), (330, false, 1)] {
            sensors.uptime = time
            sensors.inputs.idleSeconds = 600 + time
            enforcer.tick()
            #expect(enforcer.closedLidController.isActive == active, "at \(time)")
            #expect(sensors.sleepCalls == sleeps, "at \(time)")
        }
        // Waking resets the idle time without anyone being there.
        enforcer.prepareForSleep()
        sensors.inputs.idleSeconds = 0
        enforcer.didWake()
        #expect(!enforcer.closedLidController.isActive)
        sensors.inputs.humanInputCount = 2
        enforcer.tick()
        #expect(enforcer.closedLidController.isActive)
    }

    /// Regression: macOS checks a closed lid when power returns, so a plug that
    /// was loose for a second ended an overnight backup.
    @Test func briefPowerLossKeepsProtection() {
        let sensors = closedLid()
        let app = AppIdentifier.bundleID("backup")
        sensors.inputs.blockers = [Blocker(pid: 1, identifier: app, displayName: "Backup", reason: "Working")]
        let enforcer = makeEnforcer(sensors)
        enforcer.closedLidPreferences.set(ClosedLidPermission(), for: app)
        enforcer.tick()
        for (time, onBattery) in [(2.0, true), (4, true), (6, false), (18, false), (20, true), (30, true)] {
            sensors.uptime = time
            sensors.inputs.battery = BatteryState(percentage: 80, isOnBatteryPower: onBattery)
            enforcer.tick()
            #expect(enforcer.closedLidLeaseSeconds == 10, "at \(time)")
        }
        #expect(enforcer.status(for: sensors.inputs.blockers[0]) == .keepingAwake(remainingSeconds: 3, reason: .closedLid),
                "Protection that is about to end mustn’t say “no limit”")
        sensors.inputs.battery = BatteryState(percentage: 80, isOnBatteryPower: false)
        enforcer.tick()
        #expect(enforcer.status(for: sensors.inputs.blockers[0]) == .keepingAwake(remainingSeconds: nil, reason: .closedLid))
        // An app started on battery power never had external power to lose.
        let unplugged = closedLid()
        unplugged.inputs.blockers = sensors.inputs.blockers
        unplugged.inputs.battery = BatteryState(percentage: 80, isOnBatteryPower: true)
        let other = makeEnforcer(unplugged)
        other.closedLidPreferences.set(ClosedLidPermission(), for: app)
        other.tick()
        #expect(other.closedLidLeaseSeconds == 0)
        // Nor does one that starts just after unplugging: the helper refuses it.
        let late = closedLid()
        let lateEnforcer = makeEnforcer(late)
        lateEnforcer.closedLidPreferences.set(ClosedLidPermission(), for: app)
        lateEnforcer.tick()
        late.uptime = 2
        late.inputs.battery = BatteryState(percentage: 80, isOnBatteryPower: true)
        late.inputs.blockers = sensors.inputs.blockers
        lateEnforcer.tick()
        #expect(lateEnforcer.closedLidLeaseSeconds == 0)
    }

    /// Regression: macOS drops idle sleep that comes due during Keep Awake, so
    /// an idle Mac could stay awake long after the timer ended.
    @Test func idleSleepIsScheduledAgainOnceWhenKeepAwakeEnds() {
        let sensors = closedLid()
        sensors.inputs.lidState = .open
        let enforcer = makeEnforcer(sensors)
        enforcer.tick()
        #expect(sensors.idleTimerRestarts == 0)
        enforcer.keepAwake(minutes: 1)
        sensors.uptime = 30
        enforcer.tick()
        #expect(sensors.idleTimerRestarts == 0)
        for time in [60.0, 62, 90] {
            sensors.uptime = time
            enforcer.tick()
        }
        #expect(sensors.idleTimerRestarts == 1)
        enforcer.keepAwake(minutes: 1)
        enforcer.prepareForSleep()
        enforcer.didWake()
        #expect(sensors.idleTimerRestarts == 1, "Waking starts the timer anyway")
    }

    @Test func closedLidSleepLeavesAnotherUserAlone() {
        for otherUser in [true, false] {
            let sensors = closedLid()
            let enforcer = makeEnforcer(sensors)
            enforcer.keepAwake(minutes: 1)
            sensors.inputs.anotherUserIsOnConsole = otherUser
            for time in [60.0, 62, 90, 120] {
                sensors.uptime = time
                enforcer.tick()
            }
            #expect((sensors.sleepCalls == 0) == otherUser)
        }
    }

    @Test func anotherUsersMacIsLeftAlone() {
        let sensors = closedLid()
        sensors.inputs.settings = PowerSettings(timeoutSeconds: 300, source: "AC Power")
        sensors.inputs.blockers = [Blocker(pid: 1, identifier: .bundleID("video"), displayName: "Video", reason: "Playing")]
        sensors.inputs.anotherUserIsOnConsole = true
        let enforcer = makeEnforcer(sensors)
        for time in stride(from: 0.0, through: 300, by: 30) {
            sensors.uptime = time
            enforcer.tick()
        }
        #expect(sensors.sleepCalls == 0)
        sensors.inputs.anotherUserIsOnConsole = false
        enforcer.tick()
        #expect(sensors.sleepCalls == 1)
    }

    @Test func overheatingOrAnEmptyBatteryEndsProtectionAndSleeps() {
        for tooHot in [true, false] {
            let sensors = closedLid()
            let enforcer = makeEnforcer(sensors)
            enforcer.batteryPreferences.isEnabled = false
            enforcer.keepAwake(minutes: 60)
            #expect(enforcer.closedLidController.isActive)
            if tooHot {
                sensors.inputs.isTooHotForKeepAwake = true
            } else {
                sensors.inputs.battery = BatteryState(percentage: 3, isOnBatteryPower: true)
            }
            sensors.uptime = 2
            enforcer.tick()
            #expect(!enforcer.closedLidController.isActive)
            sensors.uptime = 17
            enforcer.tick()
            #expect(sensors.sleepCalls == 1)
        }
    }

    @Test func activeCallPostponesTheSleepUntilItEnds() {
        let sensors = closedLid()
        let enforcer = makeEnforcer(sensors)
        enforcer.keepAwake(minutes: 1)
        sensors.inputs.microphoneActivity = .active
        sensors.uptime = 60
        enforcer.tick()
        sensors.uptime = 90
        enforcer.tick()
        #expect(sensors.sleepCalls == 0)
        // A headset change can release the microphone in the middle of a call.
        sensors.inputs.microphoneActivity = .inactive
        sensors.uptime = 120
        enforcer.tick()
        #expect(sensors.sleepCalls == 0)
        sensors.uptime = 210
        enforcer.tick()
        #expect(sensors.sleepCalls == 1)
    }
}

struct HelperConfigurationTests {
    /// Regression: launchd limits CPU for Background jobs. Under load, pmset
    /// timed out in the helper and protection dropped or couldn't be undone.
    @Test func launchdDoesNotThrottleTheHelper() throws {
        let contents = Bundle.main.bundleURL.appendingPathComponent("Contents")
        let data = try Data(contentsOf: contents.appendingPathComponent("Library/LaunchDaemons/\(ClosedLidService.plistName)"))
        let job = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        #expect(job["ProcessType"] as? String == "Interactive")
        // The helper exits to recover from failures and to load updates.
        #expect(job["KeepAlive"] as? Bool == true)
        let program = try #require(job["BundleProgram"] as? String)
        #expect(FileManager.default.isExecutableFile(atPath: Bundle.main.bundleURL.appendingPathComponent(program).path))
    }
}
