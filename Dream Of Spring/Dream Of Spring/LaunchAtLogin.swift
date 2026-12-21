import Foundation
import Observation
import ServiceManagement
import os

@MainActor
@Observable
final class LaunchAtLogin {
    private var status: SMAppService.Status = .notRegistered
    var isEnabled: Bool { status == .enabled }
    var needsApproval: Bool { status == .requiresApproval }
    private(set) var failure: String?

    var diagnostics: String {
        let state = needsApproval ? "awaiting approval" : (isEnabled ? "on" : "off")
        return "Launch at Login: \(state); error: \(failure ?? "none")"
    }

    private static let logger = Logger(subsystem: "art.gardenplanner.dream-of-spring", category: "launch-at-login")
    private static let pollInterval: Duration = .seconds(30)

    private let readStatus: @MainActor () -> SMAppService.Status
    private let register: @MainActor () throws -> Void
    private let unregister: @MainActor () throws -> Void
    private let openSettings: @MainActor () -> Void

    init(
        startAutomatically: Bool = true,
        readStatus: @MainActor @escaping () -> SMAppService.Status = { SMAppService.mainApp.status },
        register: @MainActor @escaping () throws -> Void = { try SMAppService.mainApp.register() },
        unregister: @MainActor @escaping () throws -> Void = { try SMAppService.mainApp.unregister() },
        openSettings: @MainActor @escaping () -> Void = { SMAppService.openSystemSettingsLoginItems() }
    ) {
        self.readStatus = readStatus
        self.register = register
        self.unregister = unregister
        self.openSettings = openSettings
        refresh()
        guard startAutomatically else { return }
        // Pick up changes made outside the app (System Settings → General →
        // Login Items) so the menu toggle stays accurate without requiring a
        // relaunch. 30 s matches the enforcer's cadence.
        Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: LaunchAtLogin.pollInterval) } catch { return }
                guard let self else { return }
                self.refresh()
            }
        }
    }

    func refresh() {
        let current = readStatus()
        if status != current {
            status = current
            failure = nil
        }
    }

    /// A menu opened while approval was pending may outlive that state.
    /// Never turn a request to open Settings into a request to unregister.
    func openApprovalSettings() {
        refresh()
        if needsApproval { openSettings() }
    }

    func toggle() { setEnabled(!isEnabled) }

    func setEnabled(_ enabled: Bool) {
        refresh()
        // The menu shows a snapshot. Another app or Settings might already
        // have made the requested change while this menu was open.
        guard needsApproval || enabled != isEnabled else { return }
        let wasEnabled = isEnabled
        failure = nil
        do {
            switch status {
            case .enabled:
                try unregister()
            case .requiresApproval:
                // Already registered, but disabled by the user in Settings.
                // Registering again cannot grant approval.
                break
            default:
                try register()
            }
        } catch {
            Self.logger.error("Launch-at-login toggle failed: \(error.localizedDescription, privacy: .public)")
        }
        // Registration can throw even when macOS has accepted the request
        // and is waiting for approval. Show the resulting state.
        refresh()
        if needsApproval {
            openSettings()
        } else if isEnabled == wasEnabled {
            failure = wasEnabled
                ? "Couldn’t turn off Launch at Login. Check Login Items in System Settings."
                : "Couldn’t turn on Launch at Login. Check Login Items in System Settings."
        }
    }
}
