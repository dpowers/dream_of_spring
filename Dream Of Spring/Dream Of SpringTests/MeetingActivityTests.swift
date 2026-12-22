//
//  MeetingActivityTests.swift
//  Dream Of SpringTests
//
import Foundation
import Testing
@testable import Dream_Of_Spring

struct MeetingActivityTests {
    @Test @MainActor func assertionRefreshUpdatesMeetingProtectionAlongsideBlockers() {
        var readings = EnforcerReadings(idleSeconds: 0, settings: nil, blockers: [])
        readings.updateAssertions(AssertionReadings(blockers: [], reasons: ["WebRTC"]))
        #expect(readings.meetingActivity == .active)
        readings.updateAssertions(nil)
        #expect(!readings.assertionsAvailable)
        #expect(readings.meetingActivity == .unknown)
        readings.updateAssertions(AssertionReadings(blockers: [], reasons: []))
        #expect(readings.assertionsAvailable)
        #expect(readings.meetingActivity == .inactive)
    }

    @Test func assertionNamedForACallProtectsWithoutCapture() {
        #expect(MeetingActivity.state(assertionReasons: ["Zoom Meeting in progress"]) == .active)
    }
    /// The name Zoom really uses, from the power log during a meeting.
    @Test func zoomPlaceholderNameCountsOnlyForZoom() {
        let zoom = MeetingActivity.reason("Describe Activity Type", processName: "zoom.us")
        let other = MeetingActivity.reason("Describe Activity Type", processName: "Example")
        #expect(MeetingActivity.state(assertionReasons: [zoom]) == .active)
        #expect(MeetingActivity.state(assertionReasons: [other]) == .inactive)
        #expect(MeetingActivity.reason("Playback", processName: "zoom.us") == "Playback")
    }
    @Test(arguments: ["WebRTC has active PeerConnections", "Screen Sharing", "Active call", "AVConference",
                      "Peer Connection", "2 active calls", "Microsoft Teams Call in progress", "Currently in a call."])
    func daemonAndBrowserReasonsProtectWithoutGUIApp(reason: String) {
        #expect(MeetingActivity.state(assertionReasons: [reason]) == .active)
    }
    @Test func ordinaryPlaybackDoesNotCountAsMeeting() {
        #expect(MeetingActivity.state(assertionReasons: ["Video Wake Lock"]) == .inactive)
        #expect(MeetingActivity.state(assertionReasons: ["Inactive call", "Active callback", "In a callback"]) == .inactive)
        #expect(MeetingActivity.state(assertionReasons: []) == .inactive, "A meeting app that is merely running is not a meeting")
        #expect(MeetingActivity.state(assertionReasons: nil) == .unknown)
    }
    @Test @MainActor func cameraOffMeetingVetoesUnrelatedBlockerUntilAfterMeetingEnds() {
        let sensors = TestSensors(EnforcerReadings(idleSeconds: 3600,
            settings: PowerSettings(timeoutSeconds: 60, source: "AC Power"),
            blockers: [Blocker(pid: 1, identifier: .bundleID("browser"), displayName: "Browser", reason: "Playback")],
            meetingActivity: .active))
        let wl = Whitelist(defaults: MemoryDefaults())
        let enforcer = SleepEnforcer(whitelist: wl, batteryPreferences: .isolated(),
            closedLidPreferences: .isolated(), startAutomatically: false, uptime: { sensors.uptime },
            readInputs: { sensors.inputs }, requestSleep: { sensors.sleepCalls += 1; return true })
        enforcer.tick()
        sensors.uptime = 3600; enforcer.tick()
        #expect(sensors.sleepCalls == 0)
        sensors.inputs.meetingActivity = .unknown; sensors.uptime = 3630; enforcer.tick()
        #expect(sensors.sleepCalls == 0)
        sensors.inputs.meetingActivity = .inactive; sensors.uptime = 3660; enforcer.tick()
        sensors.uptime = 3779; enforcer.tick()
        #expect(sensors.sleepCalls == 0)
        sensors.uptime = 3780; enforcer.tick()
        #expect(sensors.sleepCalls == 1)
    }
}
