import SwiftUI
import Observation

@main
struct Dream_Of_SpringApp: App {
    @NSApplicationDelegateAdaptor(SleepApplicationDelegate.self) private var delegate
    var body: some Scene {
        Settings { EmptyView() }
    }
}

@MainActor
final class SleepApplicationDelegate: NSObject, NSApplicationDelegate {
    private var enforcer: SleepEnforcer?
    private var menuContent: MenuContent?
    private var statusItem: NSStatusItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let controller = ClosedLidController()
        if ProcessInfo.processInfo.arguments.contains("--repair-helper") {
            Task {
                await controller.repairRegistration(atStartup: true)
                start(controller)
            }
        } else {
            start(controller)
        }
    }

    private func start(_ controller: ClosedLidController) {
        let enforcer = SleepEnforcer(closedLidController: controller, startAutomatically: !EnforcementRuntime.isDisabled,
                                     requestSleep: { SleepActuator.sleepNow() },
                                     restartIdleTimer: { SleepActuator.restartIdleSleepTimer() })
        self.enforcer = enforcer
        let content = MenuContent(enforcer: enforcer, launchAtLogin: LaunchAtLogin())
        menuContent = content
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.menu = content.menu
        item.button?.setAccessibilityLabel("Dream Of Spring")
        statusItem = item
        updateIcon()
    }

    /// Observe only the icon here. Updating the status button never rebuilds
    /// the menu that AppKit is currently tracking.
    private func updateIcon() {
        let (name, state) = withObservationTracking {
            icon
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.updateIcon() }
        }
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "Dream Of Spring")
        image?.isTemplate = true
        statusItem?.button?.image = image
        // The label stays the same, so the icon's meaning needs its own text.
        statusItem?.button?.setAccessibilityValue(state)
    }

    private var icon: (name: String, state: String) {
        guard let enforcer else { return ("moon.zzz", "") }
        if enforcer.closedLidNeedsAttention { return ("exclamationmark.triangle.fill", "Warning: closed-lid protection is off") }
        if enforcer.batteryIdleLimitSeconds != nil { return ("moon.zzz.fill", "Battery limit applies") }
        if enforcer.closedLidController.isActive { return ("laptopcomputer", "Closed-lid protection active") }
        if enforcer.isPaused { return ("moon", "Forced sleep paused") }
        if enforcer.nonAlwaysAllowedBlockers.isEmpty { return ("moon.zzz", "") }
        return ("moon.zzz.fill", "Apps are asking to keep the Mac awake")
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let enforcer else { return .terminateNow }
        // The completion can be synchronous when no override is held.
        Task { @MainActor in
            enforcer.prepareForTermination { sender.reply(toApplicationShouldTerminate: true) }
        }
        return .terminateLater
    }
}
