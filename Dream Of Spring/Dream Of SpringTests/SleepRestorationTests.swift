//
//  SleepRestorationTests.swift
//  Dream Of SpringTests
//
import Foundation
import Testing
@testable import Dream_Of_Spring

@MainActor
struct SleepRestorationTests {
    enum Change: CaseIterable { case none, pause, input, microphone, assertions, permission, timer, sleepAndWake }

    @Test(arguments: Change.allCases)
    func delayedReleaseRechecksAutomaticSleep(_ change: Change) throws {
        let suite = "SleepRestorationTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let blocker = Blocker(pid: 123, identifier: .bundleID("player"), displayName: "Player", reason: "Video")
        let sensors = TestSensors(EnforcerReadings(idleSeconds: 900,
            settings: PowerSettings(timeoutSeconds: 60, source: "AC Power"), blockers: [blocker],
            battery: BatteryState(percentage: 90, isOnBatteryPower: false), humanInputCount: 1, lidState: .open))
        var release: ClosedLidController.Reply?
        let controller = ClosedLidController(disabled: false, transport: { seconds, _, _, _, reply in
            if seconds > 0 { reply(true, "") } else { release = reply }
        })
        let enforcer = SleepEnforcer(whitelist: Whitelist(defaults: defaults),
            batteryPreferences: BatteryPreferences(defaults: defaults),
            closedLidPreferences: ClosedLidPreferences(defaults: defaults),
            closedLidController: controller, startAutomatically: false, uptime: { sensors.uptime },
            readInputs: { sensors.inputs }, requestSleep: { sensors.sleepCalls += 1; return true })

        enforcer.keepAwake(minutes: 2)
        sensors.uptime = 120
        enforcer.tick()
        #expect(sensors.sleepCalls == 0)
        let complete = try #require(release)
        switch change {
        case .none: break
        case .pause: enforcer.pause(for: nil)
        case .input: sensors.inputs.humanInputCount = 2
        case .microphone: sensors.inputs.microphoneActivity = .active
        case .assertions: sensors.inputs.blockers = []
        case .permission:
            enforcer.closedLidPreferences.set(ClosedLidPermission(), for: blocker.identifier)
            enforcer.closedLidSettingsChanged()
        case .timer: enforcer.keepAwake(minutes: 1)
        case .sleepAndWake:
            enforcer.prepareForSleep()
            sensors.uptime = 900
            enforcer.didWake()
            #expect(enforcer.isCaptureProtected)
            #expect(enforcer.isMeetingProtected)
        }
        complete(true, "")
        #expect(sensors.sleepCalls == (change == .none ? 1 : 0))
        if change == .permission || change == .timer { #expect(controller.isActive) }
    }

    @Test func timedPauseSurvivesWallClockChanges() {
        let sensors = TestSensors(EnforcerReadings(idleSeconds: 0, settings: nil, blockers: []))
        let date = Date(timeIntervalSince1970: 1_000_000)
        let enforcer = SleepEnforcer(startAutomatically: false, uptime: { sensors.uptime },
            wallClock: { date.addingTimeInterval(sensors.uptime == 895 ? 3600 : 0) },
            readInputs: { sensors.inputs })
        enforcer.pause(for: 900)
        sensors.uptime = 895
        enforcer.tick()
        #expect(enforcer.isPaused)
        #expect(enforcer.pausedUntil == date.addingTimeInterval(3605))
        sensors.uptime = 900
        enforcer.tick()
        #expect(!enforcer.isPaused)
    }
}
