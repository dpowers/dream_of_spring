import AppKit
import UniformTypeIdentifiers

/// Populate once per opening. Live Observation updates must not replace menu
/// items while AppKit is tracking the pointer through a submenu.
@MainActor
final class MenuContent: NSObject, NSMenuDelegate {
    let enforcer: SleepEnforcer
    let launchAtLogin: LaunchAtLogin
    let menu = NSMenu()
    private var isOpen = false
    private var isPrepared = false

    init(enforcer: SleepEnforcer, launchAtLogin: LaunchAtLogin) {
        self.enforcer = enforcer
        self.launchAtLogin = launchAtLogin
        super.init()
        menu.autoenablesItems = false
        menu.delegate = self
    }

    /// AppKit asks for items here, before opening. It must not get new ones
    /// while the menu is open, even if something else inspects the menu.
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === self.menu, !isOpen else { return }
        prepare()
        isPrepared = true
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        isOpen = true
        if !isPrepared { prepare() }
        isPrepared = false
    }

    func menuDidClose(_ menu: NSMenu) {
        if menu === self.menu { isOpen = false }
    }

    private func prepare() {
        launchAtLogin.refresh()
        enforcer.closedLidController.refreshSupport()
        enforcer.sleepTimers.refresh()
        enforcer.refreshForMenu()
        menu.removeAllItems()
        populate(menu)
    }

    private func populate(_ menu: NSMenu) {
        addHelperWarning(to: menu)
        addStatus(to: menu)
        if !enforcer.listedBlockers.isEmpty || !enforcer.assertionsAvailable || enforcer.keepAwakeRemaining == nil {
            menu.addItem(.separator())
            addBlockers(to: menu)
        }

        menu.addItem(.separator())
        addKeepAwakeMenu(to: menu)
        if enforcer.isPaused {
            menu.addAction("Resume forced sleep") { [enforcer] in enforcer.resume() }
        } else {
            let pause = menu.addSubmenu("Pause forced sleep")
            pause.addAction("Pause for 15 minutes") { [enforcer] in enforcer.pause(for: 15 * 60) }
            pause.addAction("Pause for 1 hour") { [enforcer] in enforcer.pause(for: 60 * 60) }
            pause.addAction("Pause until I resume") { [enforcer] in enforcer.pause(for: nil) }
        }

        let policies = menu.addSubmenu("App policies")
        let savedIDs = Set(enforcer.whitelist.policies.keys).union(enforcer.closedLidPreferences.permissions.keys)
        if savedIDs.isEmpty {
            policies.addText("No saved app policies")
        } else {
            let sorted = savedIDs
                .map { (id: $0, name: $0.displayName) }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            for entry in sorted {
                let policy = enforcer.whitelist.policy(for: entry.id)
                let label: String
                if case .bundleID = entry.id {
                    label = "\(marker(for: policy))  \(entry.name) \(policySuffix(for: policy))"
                } else if case .allowUpTo = policy, enforcer.closedLidPreferences.permission(for: [entry.id]) != nil {
                    label = "\(entry.name) \(policySuffix(for: policy))"
                } else {
                    label = entry.name
                }
                addPolicyMenu(to: policies, identifier: entry.id, label: label)
            }
        }
        policies.addItem(.separator())
        policies.addAction("Add app from /Applications…") { [weak self] in
            self?.addAppToWhitelistFromPicker()
        }

        menu.addItem(.separator())
        addBatteryMenu(to: menu)
        addSleepTimersMenu(to: menu)
        if let failure = launchAtLogin.failure { addIssue(failure, to: menu) }
        if launchAtLogin.needsApproval {
            menu.addAction("Approve Launch at Login in System Settings…") { [launchAtLogin] in
                launchAtLogin.openApprovalSettings()
            }
        } else {
            let enabled = launchAtLogin.isEnabled
            menu.addAction("Launch at Login", checked: enabled) { [launchAtLogin] in
                launchAtLogin.setEnabled(!enabled)
            }
        }
        menu.addItem(.separator())
        menu.addText("Version \(appVersion)")
        menu.addAction("Copy Sleep Diagnostics") { [weak self] in self?.copyDiagnostics() }
        menu.addAction("Quit Dream Of Spring", keyEquivalent: "q") {
            NSApplication.shared.terminate(nil)
        }
    }

    private func copyDiagnostics(issue: String? = nil) {
        var report = enforcer.diagnostics + "\n" + launchAtLogin.diagnostics
        if let issue { report += "\nMenu warning: \(issue)" }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report, forType: .string)
    }

    /// Errors belong in the full-contrast title. Reserve the subtitle for the
    /// action, and keep the original error if polling clears it before a click.
    private func addIssue(_ message: String, to menu: NSMenu) {
        menu.addWarningAction(message, subtitle: "Copy Sleep Diagnostics") { [weak self] in
            self?.copyDiagnostics(issue: message)
        }
    }

    private func addHelperWarning(to menu: NSMenu) {
        let helper = enforcer.closedLidController
        if helper.isRepairing {
            menu.addText("Repairing the background helper. Keep the lid open.")
        } else if helper.needsApproval {
            addApprovalAction(to: menu, title: "Closed-lid protection is off — Open Settings…")
        } else if !helper.canUseHelper {
            addSetupAction(to: menu)
        } else if helper.canRepair && !enforcer.sleepTimers.isChanging {
            menu.addWarningAction("\(helper.message) — Repair Helper…",
                                  subtitle: "Keep the lid open. Your Mac may sleep if you close it.") { [weak self] in
                self?.confirmHelperRepair()
            }
            menu.addAction("Retry Keep Awake") { [enforcer] in
                if helper.canRepair { enforcer.tick() }
            }
        } else if helper.hasFailure {
            if enforcer.closedLidNeedsAttention {
                menu.addWarningAction(helper.message, subtitle: "Retry Keep Awake") { [enforcer] in
                    // Recheck current eligibility. Never restart an expired timer
                    // or replay the old lease after a cancellation or recovery.
                    guard helper.hasFailure, helper.canUseHelper, enforcer.closedLidNeedsAttention else { return }
                    enforcer.tick()
                }
            } else {
                addIssue(helper.message, to: menu)
            }
        } else {
            return
        }
        menu.addItem(.separator())
    }

    private func confirmHelperRepair() {
        let helper = enforcer.closedLidController
        guard helper.canRepair, !enforcer.sleepTimers.isChanging else { return }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Repair the Keep Awake helper?"
        alert.informativeText = """
        The background helper isn’t responding. Repair registers it again with macOS. If System Settings opens, turn on Dream Of Spring under Background App Activity.

        Keep the lid open until the menu confirms that closed-lid protection is active.
        """
        alert.addButton(withTitle: "Repair Helper")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { [enforcer] in await enforcer.repairKeepAwake() }
    }

    private func addSetupAction(to menu: NSMenu) {
        let helper = enforcer.closedLidController
        menu.addWarningAction("Closed-lid protection unavailable — Retry Setup",
                              subtitle: "If setup fails, reopen Dream Of Spring from Applications.") {
            helper.prepareSupport()
            if helper.needsApproval { helper.openApprovalSettings() }
        }
    }

    private func addStatus(to menu: NSMenu) {
        if enforcer.hasValidSettings {
            menu.addText(timerLine)
        } else if !enforcer.isSleepDisabledElsewhere {
            addIssue("Can’t read the sleep timer. Forced sleep is on hold.", to: menu)
        }
        // macOS also refuses requested sleep while it's turned off.
        if enforcer.isSleepDisabledElsewhere {
            addIssue("Sleep is turned off, perhaps by another keep-awake app. Forced sleep is on hold.", to: menu)
        }
        if let failure = enforcer.sleepFailure { addIssue(failure, to: menu) }
        // A timer that can't protect the Mac must not hide what happens instead.
        let timerApplies = enforcer.keepAwakeRemaining != nil && enforcer.closedLidLeaseSeconds > 0
        if enforcer.batteryWarningPlan != nil || (!timerApplies && enforcer.sleepFailure == nil) {
            switch statusLine {
            case .info(let text): menu.addText(text)
            case .issue(let message): addIssue(message, to: menu)
            case nil: break
            }
        }
        if let remaining = enforcer.keepAwakeRemaining {
            let active = enforcer.closedLidController.isActive && enforcer.closedLidLeaseSeconds > 0
            let state = active ? "Keeping awake with lid closed" : "Keep-awake timer"
            menu.addText("\(state) · \(format(seconds: remaining)) left")
        }
        let helper = enforcer.closedLidController
        if helper.canUseHelper, !helper.hasFailure,
           enforcer.keepAwakeRemaining != nil || !enforcer.closedLidPreferences.permissions.isEmpty {
            if enforcer.lidState == .unavailable {
                addIssue("Keep Awake can’t detect the lid position.", to: menu)
            } else if enforcer.closedLidSuspended {
                menu.addText("Closed-lid protection suspended until your next input")
            } else if enforcer.battery == nil {
                addIssue("Keep Awake needs a battery reading.", to: menu)
            } else if enforcer.isTooHotForKeepAwake {
                addIssue("Keep Awake is on hold. Let your Mac cool down.", to: menu)
            } else if enforcer.battery?.isTooLowForKeepAwake == true {
                addIssue("The battery is too low for Keep Awake. Connect power.", to: menu)
            } else if !helper.isActive && enforcer.closedLidLeaseSeconds > 0 {
                addIssue("Keep Awake is waiting for confirmation. Keep the lid open.", to: menu)
            }
        }
        if enforcer.batteryPreferences.isEnabled, enforcer.battery == nil,
           enforcer.lidState != .unavailable || enforcer.powerSource == "Battery Power" {
            addIssue("Battery protection is on hold. Can’t read the battery level.", to: menu)
        }
    }

    /// Groups instead of per-row icons: apps whose requests Dream Of Spring is
    /// overriding, apps a policy currently lets keep the Mac awake, and, while
    /// forced sleep is on hold, apps that are simply asking.
    private func addBlockers(to menu: NSMenu) {
        guard enforcer.assertionsAvailable else {
            addIssue("Couldn’t check which apps are blocking sleep", to: menu)
            return
        }
        let blockers = enforcer.listedBlockers
        guard !blockers.isEmpty else {
            menu.addText("No apps are asking to keep the Mac awake")
            return
        }
        let rows = blockers.map { (blocker: $0, status: enforcer.status(for: $0)) }
        if enforcer.isForcedSleepOnHold {
            // Policies and their time limits have no effect now. Only
            // closed-lid protection still depends on the app.
            let protected = rows.filter { $0.status.isClosedLid }
            let asking = rows.filter { !$0.status.isClosedLid }
            if !protected.isEmpty {
                menu.addText("Keeping the Mac awake:")
                for row in protected {
                    addBlockerRow(row.blocker, detail: keepingAwakeDetail(row.status), to: menu)
                }
            }
            if !asking.isEmpty {
                menu.addText("Asking to keep the Mac awake:")
                for row in asking { addBlockerRow(row.blocker, detail: nil, to: menu) }
            }
            return
        }
        let keepingAwake = rows.filter(\.status.isKeepingAwake)
        let overridden = rows.filter { !$0.status.isKeepingAwake }
        if !keepingAwake.isEmpty {
            menu.addText("Keeping the Mac awake:")
            for row in keepingAwake {
                addBlockerRow(row.blocker, detail: keepingAwakeDetail(row.status), to: menu)
            }
        }
        if !overridden.isEmpty {
            // An exhausted battery allowance overrides every policy; say so,
            // or allowed apps listed here look like a broken allow list.
            let batteryLimitReached = enforcer.batteryPlan?.remainingSeconds == 0
            menu.addText(batteryLimitReached ? "Overridden by the battery limit:" : "Would block sleep without Dream Of Spring:")
            for row in overridden {
                addBlockerRow(row.blocker, detail: nil, to: menu)
            }
        }
    }

    private func addBlockerRow(_ blocker: Blocker, detail: String?, to menu: NSMenu) {
        var label = "\(blocker.displayName) — \(blocker.reason)"
        if let detail { label += " · \(detail)" }
        guard blocker.acceptsPolicy else {
            menu.addText(label)
            return
        }
        addPolicyMenu(to: menu, identifier: blocker.identifier,
                      alternateIdentifiers: blocker.alternateIdentifiers, label: label)
    }

    private func keepingAwakeDetail(_ status: BlockerStatus) -> String? {
        guard case .keepingAwake(let remaining, let reason) = status else { return nil }
        if reason == .closedLid && !enforcer.closedLidController.isActive {
            return enforcer.closedLidNeedsAttention ? "lid protection off" : "waiting for lid protection"
        }
        let prefix = switch reason {
        case .alwaysAllowed, .allowedUpTo: ""
        case .closedLid: "closed-lid protection active, "
        case .notEnforced: "not enforced, "
        }
        guard let remaining else { return prefix + "no limit" }
        return prefix + "\(format(seconds: remaining)) left"
    }

    private func addApprovalAction(to menu: NSMenu, title: String) {
        menu.addWarningAction(title, subtitle: "Turn on Dream Of Spring under Background App Activity.") { [enforcer] in
            enforcer.closedLidController.openApprovalSettings()
        }
    }

    private func addKeepAwakeMenu(to menu: NSMenu) {
        let running = enforcer.keepAwakeRemaining != nil
        if running {
            menu.addAction("Cancel Keep Awake") { [enforcer] in enforcer.cancelKeepAwake() }
        }
        let choices = menu.addSubmenu("Keep Awake with Lid Closed",
                                      enabled: enforcer.closedLidController.canUseHelper)
        if running { choices.addText("Restart timer from now") }
        for minutes in [5, 15, 30, 60, 120, 240, 480] {
            choices.addAction(SleepTimerSettings.label(minutes: minutes)) { [enforcer] in
                enforcer.keepAwake(minutes: minutes)
            }
        }
        choices.addAction("Custom…") { [weak self] in self?.chooseKeepAwakeDuration() }
        choices.addItem(.separator())
        choices.addText("Works on battery and external power.")
        choices.addText("Battery protection can end the timer early.")
        choices.addText("Keep the Mac ventilated. Check status before closing the lid.")
    }

    private func chooseKeepAwakeDuration() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Keep Awake with Lid Closed"
        alert.informativeText = "Enter a duration in minutes (1–\(SleepTimerSettings.maximumMinutes))."
        let field = NSTextField(string: "30")
        field.setFrameSize(NSSize(width: 240, height: field.fittingSize.height))
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: "Start Timer")
        alert.addButton(withTitle: "Cancel")
        while alert.runModal() == .alertFirstButtonReturn {
            if let minutes = Int(field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)),
               (1...SleepTimerSettings.maximumMinutes).contains(minutes) {
                enforcer.keepAwake(minutes: minutes)
                return
            }
            alert.informativeText = "Use a whole number from 1 to \(SleepTimerSettings.maximumMinutes) minutes."
            NSSound.beep()
        }
    }

    private func addBatteryMenu(to menu: NSMenu) {
        let battery = menu.addSubmenu("Battery Protection")
        battery.addAction("Preserve battery when unattended", checked: enforcer.batteryPreferences.isEnabled) { [enforcer] in
            enforcer.batteryPreferences.isEnabled.toggle()
            enforcer.batterySettingsChanged()
        }
        let reserve = battery.addSubmenu("Reserve target", enabled: enforcer.batteryPreferences.isEnabled)
        for value in [15.0, 20.0, 25.0, 30.0] {
            reserve.addAction("\(Int(value))%\(value == 20 ? " (recommended)" : "")",
                              checked: enforcer.batteryPreferences.reservePercentage == value) { [enforcer] in
                enforcer.batteryPreferences.setReservePercentage(value)
                enforcer.batterySettingsChanged()
            }
        }
        battery.addItem(.separator())
        battery.addText("On battery, at \(Int(enforcer.batteryPreferences.reservePercentage + 10))%: up to 30 min unattended")
        battery.addText("At the reserve target: 10 min · At 10%: 3 min · At 5%: 1 min")
        battery.addText("Faster drain can shorten the 30-minute allowance")
        battery.addText("Limits override pauses, whitelists, and calls")
        if let rate = enforcer.batteryDrainPerHour {
            battery.addItem(.separator())
            battery.addText("Recent drain: ~\(String(format: "%.1f", rate)) percentage points/hour")
        }
        if let plan = enforcer.batteryPlan, !enforcer.isSleepDisabledElsewhere {
            battery.addText("Without interaction: \(format(seconds: plan.remainingSeconds)) remaining")
            if plan.reason == .approachingReserve {
                battery.addText("Allowance shortened to protect your reserve")
            }
        }
    }

    /// macOS Settings shows only display sleep on laptops; the system-sleep
    /// timer that Dream Of Spring enforces is otherwise reachable only via pmset.
    private func addSleepTimersMenu(to menu: NSMenu) {
        let timers = enforcer.sleepTimers
        let submenu = menu.addSubmenu("Sleep Timers")
        let helper = enforcer.closedLidController
        if let failure = timers.failure {
            addIssue(failure, to: menu)
            addIssue(failure, to: submenu)
        }
        if helper.isRepairing {
            submenu.addText("Repairing the background helper…")
        } else if helper.needsApproval {
            addApprovalAction(to: submenu, title: "Enable sleep timer changes in Settings…")
        } else if !helper.canUseHelper {
            addSetupAction(to: submenu)
        } else if timers.isChanging {
            submenu.addText("Updating sleep timer…")
        }
        guard let settings = timers.settings else {
            addIssue("Couldn’t read sleep timers. Reopen the menu to retry.", to: submenu)
            return
        }
        if !submenu.items.isEmpty { submenu.addItem(.separator()) }
        let canChange = helper.canUseHelper && !timers.isChanging
        for source in SleepTimerSource.allCases {
            guard let current = settings.timers[source]?.systemMinutes else { continue }
            let options = menuOptions(including: current)
            let choices = submenu.addSubmenu("\(source.label): \(SleepTimerSettings.label(minutes: current))",
                                             enabled: canChange)
            for minutes in options {
                choices.addAction(SleepTimerSettings.label(minutes: minutes), checked: minutes == current) { [enforcer] in
                    enforcer.setSleepTimer(minutes: minutes, for: source)
                }
            }
        }
    }

    private func menuOptions(including current: Int) -> [Int] {
        var options = SleepTimerSettings.presetMinutes
        if !options.contains(current) {
            options.insert(current, at: options.firstIndex { $0 == 0 || $0 > current } ?? options.endIndex)
        }
        return options
    }

    private func addPolicyMenu(to menu: NSMenu, identifier: AppIdentifier,
                               alternateIdentifiers: [AppIdentifier] = [], label: String) {
        let policyMenu = menu.addSubmenu(label)
        let identifiers = [identifier] + alternateIdentifiers
        let current = enforcer.whitelist.policy(for: identifiers)
        let lidPermission = enforcer.closedLidPreferences.permission(for: identifiers)
        // Assertions are keyed by bundle ID or exact executable path. Legacy
        // name-only policies cannot match either, but must remain removable.
        if case .processName = identifier {
            policyMenu.addText("Choose this app again to match it by its bundle ID.")
            policyMenu.addAction("Remove old policy") { [enforcer] in
                enforcer.whitelist.remove(identifier)
                enforcer.closedLidPreferences.set(nil, for: identifier)
                enforcer.tick()
            }
            return
        }
        if case .executablePath(let path) = identifier {
            policyMenu.addText(path)
        }
        policyMenu.addAction("Allow keeping awake with lid closed", checked: lidPermission != nil) { [enforcer] in
            let enabled = enforcer.closedLidPreferences.permission(for: identifiers) == nil
            enforcer.closedLidPreferences.set(enabled ? ClosedLidPermission() : nil,
                for: identifier, replacing: alternateIdentifiers)
            // A standalone program's limit has no effect without the permission.
            if !enabled, case .executablePath = identifier { enforcer.whitelist.remove(identifier) }
            enforcer.closedLidSettingsChanged()
        }
        if let lidPermission {
            policyMenu.addAction("Only on external power", checked: lidPermission.onlyOnExternalPower) { [enforcer] in
                guard let permission = enforcer.closedLidPreferences.permission(for: identifiers) else { return }
                enforcer.closedLidPreferences.set(ClosedLidPermission(onlyOnExternalPower: !permission.onlyOnExternalPower),
                    for: identifier, replacing: alternateIdentifiers)
                enforcer.closedLidSettingsChanged()
            }
            policyMenu.addText("Only while this app asks macOS to stay awake.")
            policyMenu.addText("Battery protection still applies.")
            if case .bundleID = identifier { policyMenu.addText("“Allow up to” limits this too.") }
        }
        // Standalone programs aren't enforced, so there is nothing to allow
        // except for as long as they may use the permission above.
        guard case .bundleID = identifier else {
            if lidPermission != nil {
                let isLimited = if case .allowUpTo = current { true } else { false }
                policyMenu.addItem(.separator())
                policyMenu.addAction("No time limit", checked: !isLimited) { [enforcer] in
                    enforcer.whitelist.setPolicy(nil, for: identifier)
                    enforcer.tick()
                }
                addTimeLimits(to: policyMenu, identifier: identifier, current: current)
                policyMenu.addText("Time without keyboard or pointer input, with the lid open or closed.")
            } else if current != nil {
                policyMenu.addItem(.separator())
                policyMenu.addAction("Remove unused whitelist entry") { [enforcer] in
                    enforcer.whitelist.remove(identifier)
                    enforcer.tick()
                }
            }
            return
        }
        policyMenu.addItem(.separator())
        policyMenu.addAction("Don't whitelist", checked: current == nil) { [enforcer] in
            enforcer.whitelist.setPolicy(nil, for: identifier, replacing: alternateIdentifiers)
            enforcer.tick()
        }
        policyMenu.addAction("Always allow", checked: current == .alwaysAllow) { [enforcer] in
            enforcer.whitelist.setPolicy(.alwaysAllow, for: identifier, replacing: alternateIdentifiers)
            enforcer.tick()
        }
        policyMenu.addItem(.separator())
        addTimeLimits(to: policyMenu, identifier: identifier, alternateIdentifiers: alternateIdentifiers, current: current)
    }

    private func addTimeLimits(to menu: NSMenu, identifier: AppIdentifier,
                               alternateIdentifiers: [AppIdentifier] = [], current: WhitelistPolicy?) {
        for preset in WhitelistPreset.allowUpToOptions {
            menu.addAction("Allow up to \(preset.label)", checked: current == .allowUpTo(seconds: preset.seconds)) { [enforcer] in
                enforcer.whitelist.setPolicy(.allowUpTo(seconds: preset.seconds), for: identifier, replacing: alternateIdentifiers)
                enforcer.tick()
            }
        }
    }

    private var timerLine: String {
        let source = enforcer.powerSource.isEmpty ? "" : " (\(enforcer.powerSource))"
        if enforcer.configuredTimeoutSeconds == 0 {
            return "Sleep timer: Never\(source)"
        }
        return "Sleep timer: \(format(seconds: enforcer.configuredTimeoutSeconds))\(source)"
    }

    private enum StatusLine {
        case info(String)
        case issue(String)
    }

    private var statusLine: StatusLine? {
        // Battery wording only when its limit is what will actually trigger
        // sleep; otherwise the ordinary status below is the truthful one.
        if let plan = enforcer.batteryWarningPlan {
            guard plan.remainingSeconds > 0 else { return .info("Battery limit reached for unattended use") }
            let reason = switch plan.reason {
            case .approachingReserve:
                "sleeping early to protect the \(Int(enforcer.batteryPreferences.reservePercentage))% reserve"
            case .reserve: "battery limit for unattended use"
            case .lowBattery: "low battery"
            case .criticalBattery: "critical battery"
            }
            return .info("Status: \(reason) — sleep within \(format(seconds: plan.remainingSeconds))")
        }
        // The first item already explains the helper failure.
        if enforcer.closedLidNeedsAttention { return nil }
        if enforcer.closedLidLeaseSeconds > 0 {
            return .info("An allowed app is asking to keep your Mac awake")
        }
        if enforcer.isPaused {
            if let until = enforcer.pausedUntil {
                let remaining = max(0, until.timeIntervalSinceNow)
                return .info("Status: paused (\(format(seconds: remaining)) left)")
            }
            return .info("Status: paused")
        }
        // Already explained above.
        guard enforcer.hasValidSettings, !enforcer.isSleepDisabledElsewhere else { return nil }
        if enforcer.configuredTimeoutSeconds == 0 {
            return .info("Automatic sleep is set to Never")
        }
        if !enforcer.idleTimeAvailable {
            return .issue("Can’t measure idle time. Forced sleep is on hold.")
        }
        if enforcer.meetingActivity == .active {
            return .info("Status: call or screen sharing detected — won't force sleep")
        }
        if enforcer.meetingActivity == .unknown {
            return .issue("Can’t check for calls or screen sharing. Forced sleep is on hold.")
        }
        if enforcer.cameraInUse || enforcer.microphoneInUse {
            return .info("Status: \(captureDescription) in use — won't force sleep")
        }
        if enforcer.cameraActivity == .unknown || enforcer.microphoneActivity == .unknown {
            let device = enforcer.cameraActivity == .unknown
                ? (enforcer.microphoneActivity == .unknown ? "camera or microphone" : "camera")
                : "microphone"
            return .issue("Can’t check \(device) use. Forced sleep is on hold.")
        }
        if enforcer.isCaptureProtected {
            let remaining = format(seconds: enforcer.captureQuietSecondsRemaining)
            let text = "\(enforcer.lastCaptureResetReason) · Safety wait · \(remaining) left"
            return enforcer.lastCaptureReadFailed ? .issue(text) : .info(text)
        }
        if enforcer.isMeetingProtected {
            return .info("Call safety wait · \(format(seconds: enforcer.meetingQuietSecondsRemaining)) left")
        }
        guard let deadline = enforcer.sleepDeadlineSeconds else {
            return .info(enforcer.listedBlockers.isEmpty ? "macOS controls when your Mac sleeps"
                : "Status: won’t force sleep for these programs")
        }
        if enforcer.isMacOSUpdating {
            return .info("Status: macOS is preparing an update — won’t force sleep")
        }
        guard deadline.isFinite else {
            return .info("An allowed app is keeping your Mac awake")
        }
        let remaining = deadline - enforcer.idleSeconds
        if remaining > 0 {
            return .info("Status: would force sleep in \(format(seconds: remaining))")
        }
        return .info("Status: forcing sleep")
    }

    /// Stamped with the build date (YYYY-MM-DD) by the "Stamp version with
    /// build date" run-script phase.
    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    private var captureDescription: String {
        switch (enforcer.cameraInUse, enforcer.microphoneInUse) {
        case (true, true): return "camera & microphone"
        case (true, false): return "camera"
        default: return "microphone"
        }
    }

    private func format(seconds: TimeInterval) -> String {
        guard let total = Int(exactly: max(0, seconds.rounded())) else { return "unavailable" }
        if total < 60 { return "\(total) s" }
        let m = total / 60
        let s = total % 60
        if s == 0 { return "\(m) min" }
        return "\(m) min \(s) s"
    }

    private func marker(for policy: WhitelistPolicy?) -> String {
        switch policy {
        case nil: return "•"
        case .alwaysAllow: return "○"
        case .allowUpTo: return "◐"
        }
    }

    private func policySuffix(for policy: WhitelistPolicy?) -> String {
        switch policy {
        case .allowUpTo(let s): return "(allow up to \(format(seconds: s)))"
        case .alwaysAllow: return "(always allow)"
        case nil: return ""
        }
    }

    private func addAppToWhitelistFromPicker() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.title = "Whitelist an app"
        panel.message = "Pick an app you want to allow to keep your Mac awake."
        panel.prompt = "Whitelist"
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(filePath: "/Applications")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let bid = Bundle(url: url)?.bundleIdentifier, !bid.isEmpty else {
            let alert = NSAlert()
            alert.messageText = "Couldn’t identify this app"
            alert.informativeText = "Choose an app with a bundle ID. You can allow standalone programs from the list of current blockers."
            alert.runModal()
            return
        }
        enforcer.whitelist.setPolicy(.alwaysAllow, for: .bundleID(bid))
        enforcer.tick()
    }
}

/// NSMenuItem's target is weak; the item owns its action so it lives exactly as
/// long as the snapshot. Actions that need the menu controller capture it weakly.
@MainActor
private final class ActionMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, keyEquivalent: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(performAction), keyEquivalent: keyEquivalent)
        target = self
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func performAction() { handler() }
}

@MainActor
private extension NSMenu {
    func addText(_ title: String) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        addItem(item)
    }

    func addAction(_ title: String, checked: Bool = false, keyEquivalent: String = "",
                   handler: @escaping () -> Void) {
        let item = ActionMenuItem(title: title, keyEquivalent: keyEquivalent, handler: handler)
        item.state = checked ? .on : .off
        addItem(item)
    }

    /// Keep the warning and the instructions in one keyboard-accessible action.
    func addWarningAction(_ title: String, subtitle: String, handler: @escaping () -> Void) {
        let item = ActionMenuItem(title: title, keyEquivalent: "", handler: handler)
        item.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        ])
        item.subtitle = subtitle
        item.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Warning")?
            .withSymbolConfiguration(.init(paletteColors: [.systemOrange]))
        if #available(macOS 27, *) { item.preferredImageVisibility = .visible }
        addItem(item)
    }

    func addSubmenu(_ title: String, enabled: Bool = true) -> NSMenu {
        let submenu = NSMenu(title: title)
        submenu.autoenablesItems = false
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        item.isEnabled = enabled
        addItem(item)
        return submenu
    }
}
