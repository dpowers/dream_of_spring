import AppKit
import UniformTypeIdentifiers

/// Populate once per opening. Live Observation updates must not replace menu
/// items while AppKit is tracking the pointer through a submenu.
@MainActor
final class MenuContent: NSObject, NSMenuDelegate {
    let enforcer: SleepEnforcer
    let launchAtLogin: LaunchAtLogin
    let menu = NSMenu()

    init(enforcer: SleepEnforcer, launchAtLogin: LaunchAtLogin) {
        self.enforcer = enforcer
        self.launchAtLogin = launchAtLogin
        super.init()
        menu.autoenablesItems = false
        menu.delegate = self
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        launchAtLogin.refresh()
        enforcer.closedLidController.refreshSupport()
        enforcer.sleepTimers.refresh()
        menu.removeAllItems()
        populate(menu)
    }

    private func populate(_ menu: NSMenu) {
        let helper = enforcer.closedLidController
        if helper.needsApproval {
            addApprovalAction(to: menu, title: "Closed-lid protection is off — Open Settings…")
            menu.addItem(.separator())
        } else if !helper.canUseHelper {
            menu.addWarningAction("Closed-lid protection unavailable — Retry Setup", subtitle: helper.message) {
                helper.prepareSupport()
                if helper.needsApproval { helper.openApprovalSettings() }
            }
            menu.addItem(.separator())
        }
        addStatus(to: menu)
        if !enforcer.blockers.isEmpty || enforcer.keepAwakeRemaining == nil {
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
                addPolicyMenu(to: policies, identifier: entry.id,
                              label: "\(marker(for: policy))  \(entry.name) \(policySuffix(for: policy))")
            }
        }
        policies.addItem(.separator())
        policies.addAction("Add app from /Applications…") { [weak self] in
            self?.addAppToWhitelistFromPicker()
        }

        menu.addAction("Sleep Now") { [enforcer] in enforcer.sleepNow() }

        menu.addItem(.separator())
        addBatteryMenu(to: menu)
        addSleepTimersMenu(to: menu)
        if let failure = launchAtLogin.failure { menu.addText("⚠ \(failure)") }
        if launchAtLogin.needsApproval {
            menu.addAction("Approve Launch at Login in System Settings…") { [launchAtLogin] in
                launchAtLogin.openApprovalSettings()
            }
        } else {
            menu.addAction("Launch at Login", checked: launchAtLogin.isEnabled) { [launchAtLogin] in
                launchAtLogin.toggle()
            }
        }
        menu.addItem(.separator())
        menu.addText("Version \(appVersion)")
        menu.addAction("Copy Sleep Diagnostics") { [enforcer, launchAtLogin] in
            let report = enforcer.diagnostics + "\n" + launchAtLogin.diagnostics
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(report, forType: .string)
        }
        menu.addAction("Quit Dream Of Spring", keyEquivalent: "q") {
            NSApplication.shared.terminate(nil)
        }
    }

    private func addStatus(to menu: NSMenu) {
        menu.addText(timerLine)
        if let failure = enforcer.sleepFailure {
            menu.addText("⚠ \(failure)")
        }
        if enforcer.batteryWarningPlan != nil || (enforcer.keepAwakeRemaining == nil && enforcer.sleepFailure == nil) {
            menu.addText(statusLine)
        }
        if let remaining = enforcer.keepAwakeRemaining {
            let active = enforcer.closedLidController.isActive && enforcer.closedLidLeaseSeconds > 0
            let state = active ? "Keeping awake with lid closed" : "Keep-awake timer (protection inactive)"
            menu.addText("\(state) · \(format(seconds: remaining)) left")
        }
        let helper = enforcer.closedLidController
        if helper.canUseHelper {
            if helper.hasFailure {
                menu.addText("⚠ \(helper.message)")
            } else if enforcer.keepAwakeRemaining != nil || !enforcer.closedLidPreferences.permissions.isEmpty,
                      let status = enforcer.closedLidStatus {
                menu.addText(status)
            }
        }
        if enforcer.batteryPreferences.isEnabled, enforcer.battery == nil,
           enforcer.lidState != .unavailable || enforcer.powerSource == "Battery Power" {
            menu.addText("⚠ Battery protection is on hold. Can’t read the battery level.")
        }
    }

    /// Two groups instead of per-row icons: apps whose requests Dream Of Spring
    /// is overriding, and apps a policy currently lets keep the Mac awake.
    private func addBlockers(to menu: NSMenu) {
        guard enforcer.assertionsAvailable else {
            menu.addText("⚠ Couldn’t check which apps are blocking sleep")
            return
        }
        guard !enforcer.blockers.isEmpty else {
            menu.addText("Nothing is blocking sleep")
            return
        }
        let rows = enforcer.blockers.map { (blocker: $0, status: enforcer.status(for: $0)) }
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
        if let plan = enforcer.batteryPlan {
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
            menu.addText("⚠ Check the last sleep timer change")
            submenu.addText("⚠ \(failure)")
        }
        if helper.needsApproval {
            addApprovalAction(to: submenu, title: "Enable sleep timer changes in Settings…")
        } else if !helper.canUseHelper {
            submenu.addText(helper.message)
        } else if timers.isChanging {
            submenu.addText("Updating sleep timer…")
        }
        guard let settings = timers.settings else {
            submenu.addText("Couldn’t read sleep timers. Reopen the menu to retry.")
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
        policyMenu.addAction("Allow keeping awake with lid closed", checked: lidPermission != nil) { [enforcer] in
            let enabled = enforcer.closedLidPreferences.permission(for: identifiers) == nil
            enforcer.closedLidPreferences.set(enabled ? ClosedLidPermission() : nil,
                for: identifier, replacing: alternateIdentifiers)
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
        for preset in WhitelistPreset.allowUpToOptions {
            policyMenu.addAction("Allow up to \(preset.label)", checked: current == .allowUpTo(seconds: preset.seconds)) { [enforcer] in
                enforcer.whitelist.setPolicy(.allowUpTo(seconds: preset.seconds), for: identifier, replacing: alternateIdentifiers)
                enforcer.tick()
            }
        }
    }

    private var timerLine: String {
        guard enforcer.hasValidSettings else { return "Sleep timer: unavailable" }
        let source = enforcer.powerSource.isEmpty ? "" : " (\(enforcer.powerSource))"
        if enforcer.configuredTimeoutSeconds == 0 {
            return "Sleep timer: Never\(source)"
        }
        return "Sleep timer: \(format(seconds: enforcer.configuredTimeoutSeconds))\(source)"
    }

    private var statusLine: String {
        // Battery wording only when its limit is what will actually trigger
        // sleep; otherwise the ordinary status below is the truthful one.
        if let plan = enforcer.batteryWarningPlan {
            guard plan.remainingSeconds > 0 else { return "Battery limit reached for unattended use" }
            let reason = switch plan.reason {
            case .approachingReserve:
                "sleeping early to protect the \(Int(enforcer.batteryPreferences.reservePercentage))% reserve"
            case .reserve: "battery limit for unattended use"
            case .lowBattery: "low battery"
            case .criticalBattery: "critical battery"
            }
            return "Status: \(reason) — sleep in \(format(seconds: plan.remainingSeconds))"
        }
        if enforcer.closedLidNeedsAttention {
            return "Your Mac may sleep when you close the lid."
        }
        if enforcer.closedLidLeaseSeconds > 0 {
            return "An allowed app is asking to keep your Mac awake"
        }
        if enforcer.isPaused {
            if let until = enforcer.pausedUntil {
                let remaining = max(0, until.timeIntervalSinceNow)
                return "Status: paused (\(format(seconds: remaining)) left)"
            }
            return "Status: paused"
        }
        if !enforcer.hasValidSettings {
            return "Can’t read power settings. Forced sleep is on hold."
        }
        if enforcer.configuredTimeoutSeconds == 0 {
            return "Automatic sleep is set to Never"
        }
        if !enforcer.idleTimeAvailable {
            return "Can’t measure idle time. Forced sleep is on hold."
        }
        if enforcer.meetingActivity == .active {
            return "Status: call or screen sharing detected — won't force sleep"
        }
        if enforcer.meetingActivity == .unknown {
            return "Can’t check for calls or screen sharing. Forced sleep is on hold."
        }
        if enforcer.cameraInUse || enforcer.microphoneInUse {
            return "Status: \(captureDescription) in use — won't force sleep"
        }
        if enforcer.cameraActivity == .unknown || enforcer.microphoneActivity == .unknown {
            let device = enforcer.cameraActivity == .unknown
                ? (enforcer.microphoneActivity == .unknown ? "camera or microphone" : "camera")
                : "microphone"
            return "Can’t check \(device) use. Forced sleep is on hold."
        }
        if enforcer.isCaptureProtected {
            let remaining = format(seconds: enforcer.captureQuietSecondsRemaining)
            return "\(enforcer.lastCaptureResetReason) · Safety wait · \(remaining) left"
        }
        if enforcer.isMeetingProtected {
            return "Call safety wait · \(format(seconds: enforcer.meetingQuietSecondsRemaining)) left"
        }
        guard let deadline = enforcer.sleepDeadlineSeconds else {
            return "macOS controls when your Mac sleeps"
        }
        guard deadline.isFinite else {
            return "An allowed app is keeping your Mac awake"
        }
        let remaining = deadline - enforcer.idleSeconds
        if remaining > 0 {
            return "Status: would force sleep in \(format(seconds: remaining))"
        }
        return "Status: forcing sleep"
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
        let total = max(0, Int(seconds.rounded()))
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
        let identifier: AppIdentifier
        if let bundle = Bundle(url: url), let bid = bundle.bundleIdentifier {
            identifier = .bundleID(bid)
        } else {
            identifier = .processName(url.deletingPathExtension().lastPathComponent)
        }
        enforcer.whitelist.setPolicy(.alwaysAllow, for: identifier)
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
