//
//  MenuContentTests.swift
//  Dream Of SpringTests
//

import AppKit
import ServiceManagement
import Testing
@testable import Dream_Of_Spring

@MainActor
struct MenuContentTests {
    @MainActor private final class Fixture {
        let suite = "MenuContentTests." + UUID().uuidString
        let sensors = TestSensors(EnforcerReadings(idleSeconds: 0,
            settings: PowerSettings(timeoutSeconds: 0, source: "AC Power"), blockers: []))
        let enforcer: SleepEnforcer
        let content: MenuContent

        init(controller: ClosedLidController? = nil, timers: SleepTimerController? = nil,
             login: LaunchAtLogin? = nil, sleepSucceeds: @escaping () -> Bool = { true }) {
            let defaults = UserDefaults(suiteName: suite)!
            let sensors = sensors
            enforcer = SleepEnforcer(whitelist: Whitelist(defaults: defaults),
                batteryPreferences: BatteryPreferences(defaults: defaults),
                closedLidPreferences: ClosedLidPreferences(defaults: defaults),
                closedLidController: controller, sleepTimers: timers, startAutomatically: false, uptime: { sensors.uptime },
                readInputs: { sensors.inputs }, requestSleep: { sensors.sleepCalls += 1; return sleepSucceeds() })
            content = MenuContent(enforcer: enforcer,
                launchAtLogin: login ?? LaunchAtLogin(startAutomatically: false, readStatus: { .notRegistered }))
            enforcer.tick()
        }

        func open() { content.menuWillOpen(content.menu) }
        func cleanUp() { UserDefaults.standard.removePersistentDomain(forName: suite) }
    }

    @discardableResult
    private func requireWarning(in menu: NSMenu, containing message: String) throws -> NSMenuItem {
        let matches = menu.items.filter { $0.title.contains(message) }
        try #require(matches.count == 1)
        let item = matches[0]
        #expect(item.isEnabled)
        #expect(item.action != nil)
        #expect(item.image != nil)
        #expect(item.attributedTitle?.string == item.title)
        return item
    }

    private func startAndWaitForTimeout(_ fixture: Fixture) async throws {
        fixture.sensors.inputs.lidState = .open
        fixture.sensors.inputs.battery = BatteryState(percentage: 80, isOnBatteryPower: false)
        fixture.enforcer.keepAwake(minutes: 1)
        for _ in 0..<100 {
            if fixture.enforcer.closedLidController.hasFailure { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(fixture.enforcer.closedLidController.canRepair)
        fixture.open()
    }

    @Test func timeoutOffersRepairAndSeparateRetryWithOriginalDeadline() async throws {
        var requests: [Double] = []
        let helper = ClosedLidController(disabled: false, transport: { seconds, _, _, _, reply in
            requests.append(seconds)
            if requests.count > 1 { reply(true, "") }
        }, requestTimeout: .zero, readServiceStatus: { .enabled },
            unregisterService: { Issue.record("Retry must not reset registration") })
        let fixture = Fixture(controller: helper)
        defer { fixture.cleanUp() }
        try await startAndWaitForTimeout(fixture)
        let menu = fixture.content.menu
        let warning = try requireWarning(in: menu, containing: "Keep Awake timed out")
        #expect(menu.items.first === warning)
        #expect(warning.title.contains("Repair Helper…"))
        #expect(warning.subtitle?.contains("Keep the lid open") == true)
        let retry = try #require(menu.items.firstIndex { $0.title == "Retry Keep Awake" })
        #expect(requests == [10])

        fixture.sensors.uptime = 55
        menu.performActionForItem(at: retry)
        #expect(requests == [10, 5])
        #expect(helper.isActive)
        menu.performActionForItem(at: retry)
        await fixture.enforcer.repairKeepAwake()
        #expect(requests == [10, 5], "A stale menu action must not retry after recovery")
        fixture.open()
        #expect(!menu.items.contains { $0.title.contains("Repair Helper") })
        #expect(menu.item(withTitle: "Keeping awake with lid closed · 5 s left") != nil)
        #expect(fixture.sensors.sleepCalls == 0)
    }

    @Test(arguments: [false, true])
    func repairDiscardsOldRepliesAndRechecksDeadline(expired: Bool) async throws {
        var status = SMAppService.Status.enabled
        var requests: [Double] = []
        var replies: [ClosedLidController.Reply] = []
        var repaired = false
        let helper = ClosedLidController(disabled: false, transport: { seconds, _, _, _, reply in
            requests.append(seconds)
            if repaired { reply(true, "") } else { replies.append(reply) }
        }, requestTimeout: .zero, readServiceStatus: { status },
            registerService: { status = .enabled; repaired = true },
            unregisterService: { status = .notRegistered })
        let fixture = Fixture(controller: helper)
        defer { fixture.cleanUp() }
        try await startAndWaitForTimeout(fixture)
        fixture.enforcer.tick() // Automatic retry in flight when repair is selected.
        try #require(replies.count == 2)
        fixture.sensors.uptime = expired ? 61 : 55
        await fixture.enforcer.repairKeepAwake()
        #expect(repaired)
        replies[1](false, "Old connection")
        replies[0](true, "")
        #expect(!helper.hasFailure)
        #expect(helper.isActive == !expired)
        #expect(requests == [10, 10, expired ? 0 : 5])
        #expect(fixture.sensors.sleepCalls == 0)
    }

    @Test func repairOpensSettingsOnlyWhenApprovalIsNeeded() async throws {
        var status = SMAppService.Status.enabled
        var opens = 0
        var removals = 0
        let helper = ClosedLidController(disabled: false, transport: { _, _, _, _, _ in },
            requestTimeout: .zero, readServiceStatus: { status },
            registerService: { status = .requiresApproval },
            unregisterService: { removals += 1; status = .notRegistered },
            openSettings: { opens += 1 })
        let fixture = Fixture(controller: helper)
        defer { fixture.cleanUp() }
        try await startAndWaitForTimeout(fixture)
        #expect(opens == 0 && removals == 0)
        await fixture.enforcer.repairKeepAwake()
        await fixture.enforcer.repairKeepAwake()
        #expect(opens == 1 && removals == 1)
        #expect(!helper.isActive)
        fixture.open()
        #expect(fixture.content.menu.items.first?.title.contains("Open Settings") == true)
    }

    @Test func cancellingAfterTimeoutInvalidatesBothRecoveryActions() async throws {
        var requests: [Double] = []
        let helper = ClosedLidController(disabled: false, transport: { seconds, _, _, _, reply in
            requests.append(seconds)
            if seconds == 0 { reply(true, "") }
        }, requestTimeout: .zero, readServiceStatus: { .enabled },
            unregisterService: { Issue.record("Cancelled protection must not trigger repair") })
        let fixture = Fixture(controller: helper)
        defer { fixture.cleanUp() }
        try await startAndWaitForTimeout(fixture)
        let menu = fixture.content.menu
        let retry = try #require(menu.items.firstIndex { $0.title == "Retry Keep Awake" })
        fixture.enforcer.cancelKeepAwake()
        menu.performActionForItem(at: retry)
        await fixture.enforcer.repairKeepAwake()
        #expect(requests == [10, 0])
        #expect(!helper.canRepair)
        #expect(!helper.isActive)
    }

    @Test func helperRefusalShowsItsOwnRemedyWithoutRegistrationRepair() throws {
        let helper = ClosedLidController(disabled: false, transport: { _, _, _, _, reply in
            reply(false, "Sleep is already disabled. Check other keep-awake apps.")
        })
        let fixture = Fixture(controller: helper)
        defer { fixture.cleanUp() }
        fixture.sensors.inputs.lidState = .open
        fixture.sensors.inputs.battery = BatteryState(percentage: 80, isOnBatteryPower: false)
        fixture.enforcer.keepAwake(minutes: 1)
        fixture.open()
        let menu = fixture.content.menu
        let warning = try requireWarning(in: menu, containing: "Check other keep-awake apps")
        #expect(warning.subtitle == "Retry Keep Awake")
        #expect(!menu.items.contains { $0.title.contains("Repair Helper") })
    }

    @Test func failedReleaseDoesNotOfferToRestartKeepAwake() throws {
        let helper = ClosedLidController(disabled: false, transport: { seconds, _, _, _, reply in
            reply(seconds > 0, "Keep Awake timed out. Couldn’t confirm that normal sleep was restored.")
        })
        let fixture = Fixture(controller: helper)
        defer { fixture.cleanUp() }
        fixture.sensors.inputs.lidState = .open
        fixture.sensors.inputs.battery = BatteryState(percentage: 80, isOnBatteryPower: false)
        fixture.enforcer.keepAwake(minutes: 1)
        fixture.enforcer.cancelKeepAwake()
        fixture.open()
        let warning = try requireWarning(in: fixture.content.menu, containing: "normal sleep was restored")
        #expect(fixture.content.menu.items.first === warning)
        #expect(warning.subtitle == "Copy Sleep Diagnostics")
    }

    @Test func sensorAndLoginFailuresUseEnabledWarningTitles() throws {
        let login = LaunchAtLogin(startAutomatically: false, readStatus: { .notRegistered },
            register: { throw NSError(domain: "MenuContentTests", code: 1) })
        login.toggle()
        let fixture = Fixture(login: login)
        defer { fixture.cleanUp() }
        let menu = fixture.content.menu
        fixture.sensors.inputs.settings = nil
        fixture.enforcer.tick()
        fixture.open()
        try requireWarning(in: menu, containing: "Can’t read the sleep timer")
        try requireWarning(in: menu, containing: "Couldn’t turn on Launch at Login")

        fixture.sensors.inputs.settings = PowerSettings(timeoutSeconds: 300, source: "AC Power")
        fixture.sensors.inputs.microphoneActivity = .unknown
        fixture.enforcer.tick()
        fixture.open()
        try requireWarning(in: menu, containing: "Can’t check microphone use")
        fixture.sensors.inputs.microphoneActivity = .inactive
        fixture.enforcer.tick()
        fixture.open()
        try requireWarning(in: menu, containing: "Microphone status read failed")

        fixture.enforcer.keepAwake(minutes: 1)
        fixture.open()
        try requireWarning(in: menu, containing: "can’t detect the lid position")
        fixture.sensors.inputs.lidState = .open
        fixture.enforcer.tick()
        fixture.open()
        try requireWarning(in: menu, containing: "Keep Awake needs a battery reading")
        try requireWarning(in: menu, containing: "Battery protection is on hold")
    }

    @Test(arguments: [false, true])
    func staleLoginItemDoesNotUndoAnExternalChange(initiallyEnabled: Bool) throws {
        @MainActor final class Service { var status = SMAppService.Status.notRegistered }
        let service = Service()
        service.status = initiallyEnabled ? .enabled : .notRegistered
        let login = LaunchAtLogin(startAutomatically: false, readStatus: { service.status },
            register: { Issue.record("Should not register an item the user wanted off") },
            unregister: { Issue.record("Should not unregister an item the user wanted on") })
        let fixture = Fixture(login: login)
        defer { fixture.cleanUp() }
        fixture.open()
        let menu = fixture.content.menu
        let index = try #require(menu.items.firstIndex { $0.title == "Launch at Login" })
        service.status = initiallyEnabled ? .notRegistered : .enabled
        login.refresh() // Polling updates the controller, but the open menu is frozen.
        menu.performActionForItem(at: index)
        #expect(login.isEnabled != initiallyEnabled)
        #expect(login.failure == nil)
    }

    @Test func menuRechecksBackgroundApprovalSeparatelyFromLaunchAtLogin() throws {
        @MainActor final class Services {
            var helper = SMAppService.Status.requiresApproval
            var login = SMAppService.Status.enabled
            var opens = 0
        }
        let services = Services()
        let helper = ClosedLidController(disabled: false, readServiceStatus: { services.helper },
            registerService: { Issue.record("Opening the menu must never register services") },
            openSettings: { services.opens += 1 })
        let timers = SleepTimerController(disabled: true, readSettings: {
            SleepTimerSettings(timers: [.ac: .init(systemMinutes: 5)])
        })
        let login = LaunchAtLogin(startAutomatically: false, readStatus: { services.login },
            unregister: { Issue.record("Approval action should never disable Launch at Login") },
            openSettings: { services.opens += 1 })
        let fixture = Fixture(controller: helper, timers: timers, login: login)
        defer { fixture.cleanUp() }
        let menu = fixture.content.menu
        let settings = "Closed-lid protection is off — Open Settings…"
        let keepAwake = "Keep Awake with Lid Closed"
        func timerItem() -> NSMenuItem? {
            menu.item(withTitle: "Sleep Timers")?.submenu?.item(withTitle: "On power adapter: 5 min")
        }

        fixture.open()
        #expect(services.opens == 0)
        #expect(menu.item(withTitle: "Launch at Login")?.state == .on)
        #expect(menu.item(withTitle: keepAwake)?.isEnabled == false)
        #expect(timerItem()?.isEnabled == false)
        let warning = try #require(menu.items.first)
        #expect(warning.title == settings)
        #expect(warning.isEnabled)
        #expect(warning.image != nil)
        #expect(warning.subtitle == "Turn on Dream Of Spring under Background App Activity.")
        #expect(menu.items[1].isSeparatorItem)
        #expect(!fixture.enforcer.closedLidNeedsAttention)
        menu.performActionForItem(at: 0)
        #expect(services.opens == 1)

        services.helper = .enabled
        services.login = .requiresApproval
        fixture.open()
        #expect(menu.item(withTitle: settings) == nil)
        #expect(menu.item(withTitle: "Approve Launch at Login in System Settings…") != nil)
        #expect(menu.item(withTitle: keepAwake)?.isEnabled == true)
        #expect(timerItem()?.isEnabled == true)

        services.login = .enabled
        let approveLogin = try #require(menu.items.firstIndex { $0.title.hasPrefix("Approve Launch") })
        menu.performActionForItem(at: approveLogin)
        #expect(services.opens == 1)

        services.helper = .notFound
        fixture.open()
        #expect(menu.item(withTitle: settings) == nil)
        #expect(menu.items.first?.title.contains("Retry Setup") == true)
        #expect(menu.items.first?.subtitle?.contains("reopen Dream Of Spring") == true)
        #expect(menu.item(withTitle: keepAwake)?.isEnabled == false)
        #expect(timerItem()?.isEnabled == false)
        #expect(menu.item(withTitle: "Sleep Now") == nil)
        #expect(fixture.sensors.sleepCalls == 0)
    }

    @Test func pendingLidRequestWarnsUntilApprovalAndNeverPromisesUnlimitedProtection() throws {
        @MainActor final class Service {
            var status = SMAppService.Status.requiresApproval
            var opens = 0
        }
        let service = Service()
        let helper = ClosedLidController(disabled: false, readServiceStatus: { service.status },
            openSettings: { service.opens += 1 })
        let fixture = Fixture(controller: helper)
        defer { fixture.cleanUp() }
        let app = AppIdentifier.bundleID("backup")
        fixture.enforcer.closedLidPreferences.set(ClosedLidPermission(onlyOnExternalPower: false), for: app)
        fixture.sensors.inputs.battery = BatteryState(percentage: 90, isOnBatteryPower: true)
        fixture.sensors.inputs.lidState = .open
        fixture.sensors.inputs.blockers = [Blocker(pid: 1, identifier: app, displayName: "Arq", reason: "ArqNoSleep")]
        fixture.enforcer.tick()
        fixture.open()
        let menu = fixture.content.menu
        #expect(fixture.enforcer.closedLidNeedsAttention)
        try requireWarning(in: menu, containing: "Closed-lid protection is off")
        #expect(menu.item(withTitle: "Arq — ArqNoSleep · lid protection off") != nil)
        let timers = try #require(menu.item(withTitle: "Sleep Timers")?.submenu)
        let action = try #require(timers.items.firstIndex { $0.title.contains("Enable sleep timer changes") })
        timers.performActionForItem(at: action)
        #expect(service.opens == 1)

        // Approval can arrive while AppKit is still tracking the old menu.
        service.status = .enabled
        menu.performActionForItem(at: 0)
        #expect(service.opens == 1)
        fixture.open()
        #expect(!fixture.enforcer.closedLidNeedsAttention)
        #expect(menu.items.first?.title.hasPrefix("Sleep timer") == true)
        #expect(menu.item(withTitle: "Arq — ArqNoSleep · waiting for lid protection") != nil)
    }

    @Test func retrySetupRegistersOnlyOnClickAndOpensSettingsWhenNeeded() {
        @MainActor final class Service {
            var status = SMAppService.Status.notRegistered
            var registrations = 0
            var opens = 0
        }
        let service = Service()
        let helper = ClosedLidController(disabled: false, readServiceStatus: { service.status },
            registerService: {
                service.registrations += 1
                service.status = .requiresApproval
            }, openSettings: { service.opens += 1 })
        let fixture = Fixture(controller: helper)
        defer { fixture.cleanUp() }
        fixture.open()
        #expect(service.registrations == 0)
        fixture.content.menu.performActionForItem(at: 0)
        #expect(service.registrations == 1)
        #expect(service.opens == 1)
        fixture.open()
        #expect(fixture.content.menu.items.first?.title.contains("Open Settings") == true)
        #expect(service.registrations == 1)
    }

    @Test func failedReadDoesNotClaimNothingBlocksSleep() throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        fixture.sensors.inputs.assertionsAvailable = false
        fixture.sensors.inputs.meetingActivity = .unknown
        fixture.sensors.inputs.settings = PowerSettings(timeoutSeconds: 300, source: "AC Power")
        fixture.enforcer.tick()
        fixture.open()
        let menu = fixture.content.menu
        #expect(menu.item(withTitle: "Nothing is blocking sleep") == nil)
        try requireWarning(in: menu, containing: "Couldn’t check which apps")
        try requireWarning(in: menu, containing: "Can’t check for calls")
        #expect(fixture.enforcer.diagnostics.contains("Blockers:\nunavailable"))

        fixture.sensors.inputs.assertionsAvailable = true
        fixture.sensors.inputs.meetingActivity = .inactive
        fixture.sensors.inputs.idleSeconds = nil
        fixture.enforcer.tick()
        fixture.open()
        #expect(menu.item(withTitle: "Nothing is blocking sleep") != nil)
        try requireWarning(in: menu, containing: "Can’t measure idle time")
        #expect(fixture.enforcer.diagnostics.contains("Idle: unavailable"))
    }

    @Test func missingBatteryReadingWarnsOnlyWhenBatteryProtectionApplies() {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        let menu = fixture.content.menu
        func showsWarning() -> Bool {
            fixture.enforcer.tick()
            fixture.open()
            return menu.items.contains { $0.title.contains("Battery protection is on hold") }
        }
        #expect(!showsWarning(), "A desktop may have neither a lid nor a battery")
        fixture.sensors.inputs.lidState = .open
        #expect(showsWarning())
        fixture.enforcer.batteryPreferences.isEnabled = false
        #expect(!showsWarning())
        fixture.enforcer.batteryPreferences.isEnabled = true
        fixture.sensors.inputs.battery = BatteryState(percentage: 80, isOnBatteryPower: true)
        #expect(!showsWarning())
    }

    @Test func failedSleepNowSurvivesIdlePollAndClearsOnSuccess() throws {
        var succeeds = false
        let fixture = Fixture(sleepSucceeds: { succeeds })
        defer { fixture.cleanUp() }
        fixture.enforcer.sleepNow()
        fixture.enforcer.tick()
        fixture.open()
        let menu = fixture.content.menu
        try requireWarning(in: menu, containing: "Sleep Now failed")
        succeeds = true
        fixture.enforcer.sleepNow()
        fixture.open()
        #expect(!menu.items.contains { $0.title.contains("Sleep Now failed") })
    }

    @Test func failedTimerWriteRemainsVisibleWhenReadingTimersAlsoFails() throws {
        let timers = SleepTimerController(disabled: true, readSettings: { nil },
            transport: { _, _, reply in reply(false, "Couldn’t verify the new timer") })
        let fixture = Fixture(timers: timers)
        defer { fixture.cleanUp() }
        timers.set(minutes: 5, for: .ac)
        fixture.open()
        let menu = fixture.content.menu
        try requireWarning(in: menu, containing: "Couldn’t verify the new timer")
        let submenu = try #require(menu.item(withTitle: "Sleep Timers")?.submenu)
        try requireWarning(in: submenu, containing: "Couldn’t verify the new timer")
        try requireWarning(in: submenu, containing: "Couldn’t read sleep timers")
    }

    @Test func keepAwakeMenuShowsConfirmedProtectionAndCancels() throws {
        var replies: [ClosedLidController.Reply] = []
        let controller = ClosedLidController(disabled: false, transport: { _, _, _, _, reply in
            replies.append(reply)
        })
        let fixture = Fixture(controller: controller)
        defer { fixture.cleanUp() }
        fixture.sensors.inputs.lidState = .open
        fixture.sensors.inputs.battery = BatteryState(percentage: 80, isOnBatteryPower: false)
        fixture.open()
        let menu = fixture.content.menu
        let choices = try #require(menu.item(withTitle: "Keep Awake with Lid Closed")?.submenu)
        let index = try #require(choices.items.firstIndex { $0.title == "15 min" })
        choices.performActionForItem(at: index)
        fixture.open()
        try requireWarning(in: menu, containing: "waiting for confirmation")
        try #require(replies.count == 1)
        replies.removeFirst()(true, "")
        fixture.sensors.uptime = 1
        fixture.open()
        #expect(menu.item(withTitle: "Keeping awake with lid closed · 14 min 59 s left") != nil)
        #expect(menu.item(withTitle: "Nothing is blocking sleep") == nil)
        let cancel = try #require(menu.items.firstIndex { $0.title == "Cancel Keep Awake" })
        menu.performActionForItem(at: cancel)
        try #require(replies.count == 1)
        replies.removeFirst()(true, "")
        #expect(!controller.isActive)
        #expect(fixture.enforcer.keepAwakeRemaining == nil)
    }

    @Test func pollingPreservesOpenSubtreeAndReopeningRefreshesSnapshot() throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        fixture.open()
        let menu = fixture.content.menu
        let battery = try #require(menu.item(withTitle: "Battery Protection")?.submenu)
        let reserve = try #require(battery.item(withTitle: "Reserve target")?.submenu)
        let choice = try #require(reserve.item(withTitle: "25%"))

        // Exercise repeated monitor updates, including structural changes to
        // the blocker list, while retaining the same open menu hierarchy.
        for second in 1...5 {
            fixture.sensors.uptime = Double(second)
            fixture.sensors.inputs.idleSeconds = Double(second)
            fixture.sensors.inputs.blockers = [Blocker(pid: 1, identifier: .bundleID("example"),
                displayName: "Example", reason: "Playback")]
            fixture.enforcer.tick()
        }
        fixture.enforcer.batteryPreferences.setReservePercentage(25)

        #expect(fixture.enforcer.idleSeconds == 5)
        #expect(menu.item(withTitle: "Battery Protection")?.submenu === battery)
        #expect(battery.item(withTitle: "Reserve target")?.submenu === reserve)
        #expect(reserve.item(withTitle: "25%") === choice)
        #expect(choice.state == .off)
        #expect(menu.item(withTitle: "Nothing is blocking sleep") != nil)

        fixture.open()
        #expect(menu.item(withTitle: "Nothing is blocking sleep") == nil)
        let refreshed = try #require(menu.item(withTitle: "Battery Protection")?.submenu)
        #expect(refreshed.item(withTitle: "Reserve target")?.submenu?.item(withTitle: "25%")?.state == .on)
        #expect(fixture.sensors.sleepCalls == 0)
    }

    @Test func reserveSelectionAndToggleUpdatePreferences() throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        fixture.open()
        let battery = try #require(fixture.content.menu.item(withTitle: "Battery Protection")?.submenu)
        let reserve = try #require(battery.item(withTitle: "Reserve target")?.submenu)
        reserve.performActionForItem(at: reserve.indexOfItem(withTitle: "30%"))
        #expect(fixture.enforcer.batteryPreferences.reservePercentage == 30)

        battery.performActionForItem(at: battery.indexOfItem(withTitle: "Preserve battery when unattended"))
        #expect(!fixture.enforcer.batteryPreferences.isEnabled)
        fixture.open()
        let refreshed = try #require(fixture.content.menu.item(withTitle: "Battery Protection")?.submenu)
        #expect(refreshed.item(withTitle: "Reserve target")?.isEnabled == false)
        #expect(refreshed.item(withTitle: "Preserve battery when unattended")?.state == .off)
    }

    @Test func standaloneProgramsOfferOnlyApplicablePermissions() throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        let program = AppIdentifier.executablePath("/opt/bin/backup")
        fixture.enforcer.whitelist.setPolicy(.alwaysAllow, for: program)
        fixture.sensors.inputs.blockers = [Blocker(pid: 1, identifier: program, displayName: "Backup",
            reason: "Working", participatesInEnforcement: false)]
        fixture.enforcer.tick()
        fixture.open()
        let menu = try #require(fixture.content.menu.items.first { $0.title.hasPrefix("Backup —") }?.submenu)
        #expect(menu.item(withTitle: "/opt/bin/backup") != nil)
        #expect(menu.item(withTitle: "Always allow") == nil)
        #expect(menu.item(withTitle: "Allow up to 15 minutes") == nil)
        let remove = try #require(menu.items.firstIndex { $0.title == "Remove unused whitelist entry" })
        menu.performActionForItem(at: remove)
        #expect(fixture.enforcer.whitelist.policy(for: program) == nil)
        let allow = try #require(menu.items.firstIndex { $0.title == "Allow keeping awake with lid closed" })
        menu.performActionForItem(at: allow)
        #expect(fixture.enforcer.closedLidPreferences.permission(for: [program]) != nil)
    }

    @Test func legacyNameOnlyPoliciesCanBeRemoved() throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        let name = AppIdentifier.processName("Old app")
        fixture.enforcer.whitelist.setPolicy(.alwaysAllow, for: name)
        fixture.enforcer.closedLidPreferences.set(ClosedLidPermission(), for: name)
        fixture.open()
        let menu = try #require(fixture.content.menu.item(withTitle: "App policies")?.submenu?.item(withTitle: "Old app")?.submenu)
        let remove = try #require(menu.items.firstIndex { $0.title == "Remove old policy" })
        menu.performActionForItem(at: remove)
        #expect(fixture.enforcer.whitelist.policy(for: name) == nil)
        #expect(fixture.enforcer.closedLidPreferences.permission(for: [name]) == nil)
    }

    @Test func nestedPolicyActionsPreserveAliasHandling() throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        let app = AppIdentifier.bundleID("example.app")
        let helper = AppIdentifier.bundleID("example.helper")
        fixture.enforcer.whitelist.setPolicy(.alwaysAllow, for: helper)
        fixture.sensors.inputs.blockers = [Blocker(pid: 1, identifier: app,
            displayName: "Example", reason: "Playback", alternateIdentifiers: [helper])]
        fixture.enforcer.tick()
        fixture.open()
        let policies = try #require(fixture.content.menu.items.first { $0.title.contains("Example — Playback") }?.submenu)
        #expect(policies.item(withTitle: "Always allow")?.state == .on)
        policies.performActionForItem(at: policies.indexOfItem(withTitle: "Allow up to 15 minutes"))
        #expect(fixture.enforcer.whitelist.policy(for: app) == .allowUpTo(seconds: 900))
        #expect(fixture.enforcer.whitelist.policy(for: helper) == nil)

        policies.performActionForItem(at: policies.indexOfItem(withTitle: "Allow keeping awake with lid closed"))
        #expect(fixture.enforcer.closedLidPreferences.permission(for: [app])?.onlyOnExternalPower == true)
    }

    @Test func blockersAreGroupedByWhetherTheyKeepTheMacAwake() throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        fixture.sensors.inputs.settings = PowerSettings(timeoutSeconds: 300, source: "AC Power")
        fixture.sensors.inputs.idleSeconds = 315
        fixture.enforcer.whitelist.setPolicy(.allowUpTo(seconds: 900), for: .bundleID("video"))
        fixture.sensors.inputs.blockers = [
            Blocker(pid: 1, identifier: .bundleID("video"), displayName: "Video", reason: "Playback"),
            Blocker(pid: 2, identifier: .bundleID("other"), displayName: "Other", reason: "Sync")
        ]
        fixture.enforcer.tick()
        fixture.open()
        let titles = fixture.content.menu.items.map(\.title)
        let awake = try #require(titles.firstIndex(of: "Keeping the Mac awake:"))
        let overridden = try #require(titles.firstIndex(of: "Would block sleep without Dream Of Spring:"))
        #expect(titles[awake + 1] == "Video — Playback · 10 min left")
        #expect(titles[overridden + 1] == "Other — Sync")
        #expect(fixture.sensors.sleepCalls == 0)
    }

    /// Regression: an exhausted battery allowance overrides allow-listed apps;
    /// the group header must say why, or the allow list looks broken.
    @Test func exhaustedBatteryAllowanceLabelsOverriddenApps() throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        fixture.enforcer.whitelist.setPolicy(.alwaysAllow, for: .bundleID("backup"))
        fixture.sensors.inputs.blockers = [
            Blocker(pid: 1, identifier: .bundleID("backup"), displayName: "Backup", reason: "NoSleep")
        ]
        // Below a 20% reserve on battery: at most 10 minutes without input.
        fixture.sensors.inputs.battery = BatteryState(percentage: 16, isOnBatteryPower: true)
        // The tracker measures from its first sample (at uptime 0), so advance
        // the clock with no new input instead of only reporting idle time.
        fixture.sensors.uptime = 700
        fixture.sensors.inputs.humanIdleSeconds = 700
        fixture.sensors.inputs.idleSeconds = 700
        fixture.enforcer.tick()
        #expect(fixture.enforcer.batteryPlan?.remainingSeconds == 0)
        fixture.open()
        let titles = fixture.content.menu.items.map(\.title)
        let header = try #require(titles.firstIndex(of: "Overridden by the battery limit:"))
        #expect(titles[header + 1] == "Backup — NoSleep")
        #expect(!titles.contains("Would block sleep without Dream Of Spring:"))
    }
}
