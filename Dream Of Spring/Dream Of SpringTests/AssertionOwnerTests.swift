//
//  AssertionOwnerTests.swift
//  Dream Of SpringTests
//
import Foundation
import Testing
@testable import Dream_Of_Spring

struct AssertionOwnerTests {
    private let parent = AssertionOwner(bundleID: "com.example.Backup", displayName: "Backup")
    private let helper = AssertionOwner(bundleID: "com.example.Backup.Agent", displayName: "Backup Agent")

    @Test func unregisteredEmbeddedHelperResolvesToParentApp() {
        let owner = resolve(path: "/Applications/Backup.app/Contents/Resources/Agent.app/Contents/MacOS/Agent")
        #expect(owner?.bundleID == parent.bundleID)
        #expect(owner?.displayName == parent.displayName)
        #expect(owner?.alternateBundleIDs == [helper.bundleID])
    }

    @Test func registeredHelperUsesParentAndRetainsLegacyIdentifier() {
        let owner = resolve(path: "/Applications/Backup.app/Contents/Resources/Agent.app/Contents/MacOS/Agent", runningApp: helper)
        #expect(owner?.bundleID == parent.bundleID)
        #expect(owner?.alternateBundleIDs == [helper.bundleID])
    }

    @Test func xpcServiceAndBareHelperResolveToContainingApp() {
        for path in ["/Applications/Backup.app/Contents/XPCServices/Worker.xpc/Contents/MacOS/Worker",
                     "/Applications/Backup.app/Contents/MacOS/BackgroundWorker"] {
            #expect(resolve(path: path)?.bundleID == parent.bundleID)
        }
    }

    /// Regression: audio in Safari counted as `com.apple.WebKit.GPU`, so
    /// "Always allow" for Safari didn't protect it.
    @Test func systemServiceBelongsToTheAppItWorksFor() {
        let service = AssertionOwner(bundleID: "com.apple.WebKit.GPU", displayName: "Graphics and Media")
        let path = "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.GPU.xpc/Contents/MacOS/com.apple.WebKit.GPU"
        let owner = resolve(path: path, runningApp: service, host: parent)
        #expect(owner?.bundleID == parent.bundleID)
        #expect(owner?.displayName == parent.displayName)
        #expect(owner?.alternateBundleIDs == [service.bundleID])
        #expect(owner?.isBackgroundProgram == false)
        #expect(resolve(path: path, runningApp: service)?.isBackgroundProgram == true)
        // Services inside an app, and tools that aren't services, never ask.
        #expect(resolve(path: "/Applications/Backup.app/Contents/XPCServices/Worker.xpc/Contents/MacOS/Worker", host: service)?.bundleID == parent.bundleID)
        #expect(resolve(path: "/usr/bin/caffeinate", host: parent) == nil)
    }

    @Test func directAppsAndMissingExecutableKeepTheirIdentity() {
        #expect(resolve(path: "/Applications/Backup.app/Contents/MacOS/Backup", runningApp: parent) == parent)
        #expect(AssertionOwnerResolver.resolve(runningApp: parent, executableURL: nil, bundleAt: { _ in nil }) == parent)
    }

    @Test func unrelatedDaemonsAndInvalidAppDirectoriesRemainExcluded() {
        #expect(resolve(path: "/usr/libexec/powerd") == nil)
        #expect(resolve(path: "/tmp/NotABundle.app/bin/worker") == nil)
    }

    /// Regression: Handoff, contact syncing and Software Update counted as apps,
    /// so they could be the reason for forced sleep.
    @Test func backgroundPartsOfMacOSAreNotApps() {
        let daemon = AssertionOwner(bundleID: "com.apple.sharingd", displayName: "sharingd")
        func isBackground(_ path: String, inApp: Bool, hasDockIcon: Bool = false) -> Bool? {
            AssertionOwnerResolver.resolve(runningApp: daemon, executableURL: URL(filePath: path), hasDockIcon: hasDockIcon,
                bundleAt: { _ in inApp ? parent : nil })?.isBackgroundProgram
        }
        #expect(isBackground("/usr/libexec/sharingd", inApp: false) == true)
        #expect(isBackground("/opt/agent/bin/agent", inApp: false) == true)
        #expect(isBackground("/System/Library/PrivateFrameworks/A.framework/Update.app/Contents/MacOS/Update", inApp: true) == true)
        #expect(isBackground("/System/Volumes/Preboot/Cryptexes/OS/System/Library/A.framework/Update.app/Contents/MacOS/Update", inApp: true) == true)
        #expect(isBackground("/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder", inApp: true, hasDockIcon: true) == false)
        #expect(isBackground("/System/Applications/Music.app/Contents/MacOS/Music", inApp: true) == false)
        #expect(isBackground("/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app/Contents/MacOS/Safari", inApp: true) == false)
        #expect(isBackground("/Applications/Menu Bar Player.app/Contents/MacOS/Player", inApp: true) == false)
    }

    @Test @MainActor func unregisteredLiveHelperUsesExecutablePathAndBundleMetadata() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let parentURL = directory.appendingPathComponent("Backup.app")
        let helperURL = parentURL.appendingPathComponent("Contents/Resources/Agent.app")
        for (url, identity) in [(parentURL, parent), (helperURL, helper)] {
            let contents = url.appendingPathComponent("Contents")
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            let plist = try PropertyListSerialization.data(fromPropertyList: [
                "CFBundleIdentifier": identity.bundleID, "CFBundleName": identity.displayName,
                "CFBundlePackageType": "APPL", "CFBundleExecutable": "Agent"
            ], format: .xml, options: 0)
            try plist.write(to: contents.appendingPathComponent("Info.plist"))
        }
        let executable = helperURL.appendingPathComponent("Contents/MacOS/Agent")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(filePath: "/bin/sleep"), to: executable)
        // This pauses only the fixture process; it never requests system sleep.
        let process = Process()
        process.executableURL = executable
        process.arguments = ["30"]
        try process.run()
        defer { process.terminate(); process.waitUntilExit() }
        let owner = try #require(PowerInfo.assertionOwner(pid: process.processIdentifier))
        #expect(owner.bundleID == parent.bundleID)
        #expect(owner.displayName == parent.displayName)
        #expect(owner.alternateBundleIDs == [helper.bundleID])
    }

    @Test(arguments: ["com.example.Backup", "com.example.Backup.Agent"])
    @MainActor func parentAndLegacyHelperWhitelistProtectAgainstAnUnrelatedBlocker(allowedBundleID: String) throws {
        let owner = try #require(resolve(path: "/Applications/Backup.app/Contents/Resources/Agent.app/Contents/MacOS/Agent"))
        let defaults = MemoryDefaults()
        let whitelist = Whitelist(defaults: defaults)
        whitelist.setPolicy(.alwaysAllow, for: .bundleID(allowedBundleID))
        let sensors = TestSensors(EnforcerReadings(idleSeconds: 3600,
            settings: PowerSettings(timeoutSeconds: 600, source: "AC Power"),
            blockers: [Blocker(pid: 1, identifier: .bundleID(owner.bundleID), displayName: owner.displayName,
                               reason: "Backup", alternateIdentifiers: owner.alternateBundleIDs.map(AppIdentifier.bundleID)),
                       Blocker(pid: 2, identifier: .bundleID("com.example.Editor"), displayName: "Editor", reason: "Working")]))
        let enforcer = SleepEnforcer(whitelist: whitelist, batteryPreferences: .isolated(),
            closedLidPreferences: .isolated(), startAutomatically: false, uptime: { sensors.uptime },
            readInputs: { sensors.inputs }, requestSleep: { sensors.sleepCalls += 1; return true })
        enforcer.tick()
        sensors.uptime = 120
        enforcer.tick()
        #expect(enforcer.sleepDeadlineSeconds == .infinity)
        #expect(sensors.sleepCalls == 0)
        #expect(!enforcer.activeBlockers.contains { $0.pid == 1 })
        #expect(!enforcer.nonAlwaysAllowedBlockers.contains { $0.pid == 1 })
        whitelist.remove(.bundleID(allowedBundleID))
        enforcer.tick()
        #expect(sensors.sleepCalls == 1)
    }

    private func resolve(path: String, runningApp: AssertionOwner? = nil, host: AssertionOwner? = nil) -> AssertionOwner? {
        AssertionOwnerResolver.resolve(runningApp: runningApp, executableURL: URL(filePath: path), host: { host }) { url in
            switch url.path {
            case "/Applications/Backup.app": return parent
            case "/Applications/Backup.app/Contents/Resources/Agent.app": return helper
            default: return nil
            }
        }
    }

    @Test func daemonAssertionsHeldForAnotherProcessAreRecognised() {
        let forGame: [String: Any] = ["AssertType": "PreventUserIdleSystemSleep", "AssertionOnBehalfOfPID": NSNumber(value: 65930)]
        #expect(PowerInfo.clientPID(of: forGame, ownerPID: 748) == 65930)
        #expect(PowerInfo.clientPID(of: forGame, ownerPID: 65930) == nil)
        #expect(PowerInfo.clientPID(of: ["AssertType": "PreventUserIdleSystemSleep"], ownerPID: 748) == nil)
    }

    /// Regression: `caffeinate -w` for a shell was hidden although nothing
    /// else represented it, so the menu said that nothing was blocking sleep.
    @Test func assertionsForAnotherProcessAreDuplicatesOnlyWhenThatProcessIsListed() {
        func row(_ pid: pid_t, _ name: String, client: pid_t? = nil) -> (blocker: Blocker, client: pid_t?) {
            (Blocker(pid: pid, identifier: .executablePath("/usr/bin/" + name), displayName: name, reason: "Working"), client)
        }
        let game = row(10, "game")
        let daemon = row(20, "daemon", client: 10)
        let caffeinate = row(30, "caffeinate", client: 40)
        #expect(PowerInfo.markingDuplicates([daemon, game, caffeinate]).map(\.duplicatesClient) == [true, false, false])
        #expect(PowerInfo.markingDuplicates([daemon]).map(\.duplicatesClient) == [false])
        // One daemon working for another must not make both disappear.
        #expect(PowerInfo.markingDuplicates([row(1, "a", client: 2), row(2, "b", client: 1)]).allSatisfy { !$0.duplicatesClient })
    }

    /// Regression: an app that only has audio open wasn't listed, and could
    /// keep the Mac awake forever.
    @Test func audioCountsForItsAppUnlessTheAppAlreadyAsks() {
        func audio(_ pid: pid_t, _ id: String) -> (blocker: Blocker, client: pid_t?) {
            (Blocker(pid: pid, identifier: .bundleID(id), displayName: id, reason: "Using audio",
                     isAssertedByAudioDaemon: true), pid)
        }
        let browser: (blocker: Blocker, client: pid_t?) = (Blocker(pid: 1, identifier: .bundleID("browser"),
            displayName: "Browser", reason: "Playing video"), nil)
        let rows = PowerInfo.markingDuplicates([audio(2, "browser"), browser, audio(5, "synth"), audio(6, "synth")])
        #expect(rows.map(\.pid) == [1, 5], "A browser's audio helper is part of the browser")
        #expect(rows[1].participatesInEnforcement)
        #expect(!rows[1].requestsSystemSleepPrevention, "Playing audio isn't a request to run with the lid closed")
    }

    @Test func informationalRowDoesNotHideEnforcedAudio() {
        let backup = Blocker(pid: 1, identifier: .bundleID("app"), displayName: "App", reason: "Burning",
                             assertionType: "PreventSystemSleep", participatesInEnforcement: false)
        let audio = Blocker(pid: 1, identifier: .bundleID("app"), displayName: "App", reason: "Using audio",
                            isAssertedByAudioDaemon: true)
        #expect(PowerInfo.markingDuplicates([(backup, nil), (audio, 1)]) == [backup, audio])
    }

    /// Regression: the menu said that `caffeinate -s` keeps the Mac awake on
    /// battery power, where macOS ignores it.
    @Test func ineffectiveRequestIsLeftOutOnBattery() {
        let app = Blocker(pid: 1, identifier: .bundleID("app"), displayName: "App", reason: "Burning",
                          assertionType: "PreventSystemSleep", participatesInEnforcement: false)
        let tool = Blocker(pid: 2, identifier: .executablePath("/usr/bin/caffeinate"), displayName: "caffeinate",
                           reason: "Working", participatesInEnforcement: false)
        #expect(PowerInfo.markingDuplicates([(app, nil), (tool, 1)]).map(\.duplicatesClient) == [false, true])
        #expect(PowerInfo.markingDuplicates([(app, nil), (tool, 1)], onBatteryPower: true) == [tool])
    }

    @Test @MainActor func duplicateRowKeepsItsOwnClosedLidPermission() {
        let daemon = AppIdentifier.executablePath("/usr/bin/caffeinate")
        let client = Blocker(pid: 10, identifier: .bundleID("editor"), displayName: "Editor", reason: "Video",
                             assertionType: "NoDisplaySleepAssertion")
        let duplicate = Blocker(pid: 20, identifier: daemon, displayName: "caffeinate", reason: "Working",
                                participatesInEnforcement: false, duplicatesClient: true)
        let sensors = TestSensors(EnforcerReadings(idleSeconds: 0, settings: PowerSettings(timeoutSeconds: 600, source: "AC Power"),
            blockers: [client, duplicate], battery: BatteryState(percentage: 80, isOnBatteryPower: false), lidState: .closed))
        let enforcer = SleepEnforcer(whitelist: Whitelist(defaults: MemoryDefaults()), batteryPreferences: .isolated(),
            closedLidPreferences: .isolated(), startAutomatically: false, uptime: { sensors.uptime }, readInputs: { sensors.inputs })
        enforcer.tick()
        #expect(enforcer.listedBlockers == [client])
        enforcer.closedLidPreferences.set(ClosedLidPermission(), for: daemon)
        enforcer.tick()
        #expect(enforcer.closedLidLeaseSeconds == 10)
        #expect(enforcer.listedBlockers == [client, duplicate])
    }

    /// Reads live assertions. Creates one that lasts only for this test.
    @Test @MainActor func standaloneDisplayAssertionIsReportedLive() throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/caffeinate")
        process.arguments = ["-d", "-t", "20"]
        try process.run()
        defer { process.terminate(); process.waitUntilExit() }
        var row: Blocker?
        for _ in 0..<100 where row == nil {
            usleep(20_000)
            row = PowerInfo.assertionSnapshot()?.blockers.first { $0.pid == process.processIdentifier }
        }
        let found = try #require(row)
        #expect(found.assertionType == "PreventUserIdleDisplaySleep")
        #expect(found.identifier == .executablePath("/usr/bin/caffeinate"))
        #expect(!found.participatesInEnforcement)
        #expect(!found.acceptsPolicy)
    }
}
