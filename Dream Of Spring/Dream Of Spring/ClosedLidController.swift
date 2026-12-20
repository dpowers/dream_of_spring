//
//  ClosedLidController.swift
//  Dream Of Spring
//
import Foundation
import Observation
import OSLog
import ServiceManagement

@MainActor @Observable
final class ClosedLidController {
    typealias Reply = @MainActor (Bool, String) -> Void
    typealias Transport = @MainActor (Double, Bool, Bool, Double, @escaping Reply) -> Void

    private(set) var isActive = false
    private(set) var message = "Checking the background helper"
    var needsApproval: Bool { serviceStatus == .requiresApproval }
    // An operation can fail even when the helper is registered. Keep retries
    // available in that case, including timer edits after a lid-only failure.
    var canUseHelper: Bool { serviceStatus == nil || serviceStatus == .enabled }
    private(set) var hasFailure = false
    private let disabled: Bool
    private let transport: Transport?
    private let readServiceStatus: @MainActor () -> SMAppService.Status
    private let registerService: @MainActor () throws -> Void
    private let openSettings: @MainActor () -> Void
    private var serviceStatus: SMAppService.Status?
    private var connection: NSXPCConnection?
    private var generation = 0
    private var inFlight = false
    private var pending = Request(seconds: 0, allowOnBattery: false, protectBattery: true, reserve: 20)
    private var releaseWaiters: [Reply] = []
    private var possiblyActiveUntil: TimeInterval = 0
    private var timeoutTask: Task<Void, Never>?

    private struct Request: Equatable {
        var seconds: Double
        var allowOnBattery: Bool
        var protectBattery: Bool
        var reserve: Double
    }

    init(disabled: Bool = EnforcementRuntime.isDisabled, transport: Transport? = nil,
         readServiceStatus: @MainActor @escaping () -> SMAppService.Status = {
             SMAppService.daemon(plistName: ClosedLidService.plistName).status
         },
         registerService: @MainActor @escaping () throws -> Void = {
             try SMAppService.daemon(plistName: ClosedLidService.plistName).register()
         },
         openSettings: @MainActor @escaping () -> Void = { SMAppService.openSystemSettingsLoginItems() }) {
        self.disabled = disabled
        self.transport = transport
        self.readServiceStatus = readServiceStatus
        self.registerService = registerService
        self.openSettings = openSettings
    }

    /// Registration is part of normal startup, not a second feature permission.
    /// macOS approval is still required for a privileged daemon. Do not repeatedly
    /// register a denied service or open Settings without a user action.
    func prepareSupport() {
        guard !disabled, transport == nil else { return }
        do {
            let status = readServiceStatus()
            if status == .notRegistered || status == .notFound { try registerService() }
            refreshSupport()
            Logger(subsystem: ClosedLidService.name, category: "Setup").info("Background helper status: \(self.serviceStatus?.rawValue ?? -1)")
        } catch {
            refreshSupport()
            // macOS can register the daemon, then reject bootstrapping until
            // approval. That is a pending permission, not a setup failure.
            if needsApproval || serviceStatus == .enabled { return }
            hasFailure = true
            message = "Couldn’t set up the helper. Reopen Dream Of Spring from Applications."
            Logger(subsystem: ClosedLidService.name, category: "Setup").error("Closed-lid registration failed: \(String(describing: error), privacy: .public)")
        }
    }

    func openApprovalSettings() {
        refreshSupport()
        if needsApproval { openSettings() }
    }

    /// An approved registration can still point at an old build’s signing
    /// requirements. Wait for removal before normal startup registers the
    /// installed copy. Never reset a service awaiting user approval.
    func resetRegistrationAtStartup(unregister: @MainActor () async throws -> Void = {
        try await SMAppService.daemon(plistName: ClosedLidService.plistName).unregister()
    }) async {
        guard !disabled, transport == nil, readServiceStatus() == .enabled else { return }
        do {
            try await unregister()
        } catch {
            refreshSupport()
            if !needsApproval {
                hasFailure = true
                message = "Couldn’t repair the helper. Reinstall Dream Of Spring and try again."
                Logger(subsystem: ClosedLidService.name, category: "Setup").error("Helper repair failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    func refreshSupport() {
        guard !disabled, transport == nil else { return }
        let status = readServiceStatus()
        guard status != serviceStatus else { return }
        serviceStatus = status
        if status != .enabled { isActive = false }
        hasFailure = status != .enabled && !needsApproval
        if needsApproval {
            message = "Allow Dream Of Spring to run in the background"
        } else if status == .enabled {
            if !isActive { message = "Ready for closed-lid use and sleep timer changes" }
        } else {
            message = "Helper unavailable. Reopen Dream Of Spring from Applications."
        }
    }

    func update(seconds: Double, allowOnBattery: Bool = false, protectBattery: Bool, reserve: Double) {
        pending = Request(seconds: seconds, allowOnBattery: allowOnBattery, protectBattery: protectBattery, reserve: reserve)
        sendPending()
    }

    /// Sleep must wait for restoration of SleepDisabled, rather than racing it.
    func releaseForSleep(_ reply: @escaping Reply) {
        pending.seconds = 0
        releaseWaiters.append(reply)
        sendPending()
    }

    private func sendPending() {
        refreshSupport()
        guard !inFlight else { return }
        if !releaseWaiters.isEmpty { pending.seconds = 0 }
        let request = pending
        if disabled {
            finishRelease(success: true, message: "")
            return
        }
        if request.seconds == 0 && !isActive && possiblyActiveUntil <= ProcessInfo.processInfo.systemUptime {
            finishRelease(success: true, message: "")
            return
        }
        guard canUseHelper else {
            finishRelease(success: possiblyActiveUntil <= ProcessInfo.processInfo.systemUptime, message: message)
            return
        }
        inFlight = true
        generation += 1
        let ticket = generation
        if request.seconds > 0 {
            possiblyActiveUntil = ProcessInfo.processInfo.systemUptime + ClosedLidService.maximumLeaseSeconds
        }
        timeoutTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard let self, self.inFlight, self.generation == ticket else { return }
            self.connection?.invalidate()
            self.connection = nil
            self.complete(ticket: ticket, request: request, success: false,
                detail: request.seconds > 0
                    ? "Keep Awake timed out. Your Mac may sleep when you close the lid."
                    : "Keep Awake timed out. Couldn’t confirm that normal sleep was restored.")
        }
        let reply: Reply = { [weak self] success, detail in
            self?.complete(ticket: ticket, request: request, success: success, detail: detail)
        }
        if let transport {
            transport(request.seconds, request.allowOnBattery, request.protectBattery, request.reserve, reply)
        } else {
            if connection == nil {
                guard let requirement = ClosedLidService.helperRequirement else {
                    complete(ticket: ticket, request: request, success: false, detail: "Use a signed copy of Dream Of Spring for closed-lid protection")
                    return
                }
                let client = NSXPCConnection(machServiceName: ClosedLidService.name, options: .privileged)
                client.setCodeSigningRequirement(requirement)
                client.remoteObjectInterface = NSXPCInterface(with: ClosedLidServiceProtocol.self)
                client.resume()
                connection = client
            }
            let proxy = connection?.remoteObjectProxyWithErrorHandler { error in
                Logger(subsystem: ClosedLidService.name, category: "Setup").error("Helper connection failed: \(String(describing: error), privacy: .public)")
                Task { @MainActor in
                    reply(false, request.seconds > 0
                        ? "Can’t reach the helper. Your Mac may sleep when you close the lid."
                        : "Can’t reach the helper to confirm that normal sleep is back.")
                }
            } as? ClosedLidServiceProtocol
            proxy?.setLease(seconds: request.seconds, allowOnBattery: request.allowOnBattery, protectBattery: request.protectBattery,
                reserve: request.reserve) { success, detail in
                    Task { @MainActor in reply(success, detail) }
                }
        }
    }

    private func complete(ticket: Int, request: Request, success: Bool, detail: String) {
        guard inFlight, generation == ticket else { return }
        timeoutTask?.cancel()
        inFlight = false
        // A reply sent before approval was revoked cannot confirm current protection.
        if canUseHelper {
            isActive = success && request.seconds > 0
            hasFailure = !success
            message = success ? (isActive ? "Closed-lid protection active" : "Closed-lid protection released") : detail
        }
        if success && request.seconds == 0 { possiblyActiveUntil = 0 }
        if !success {
            connection?.invalidate()
            connection = nil
        }
        if request.seconds == 0 { finishRelease(success: success, message: detail) }
        // A release requested while a renewal was in flight must be sent even
        // if that renewal failed: its effect on the system may be uncertain.
        if pending != request || !releaseWaiters.isEmpty { sendPending() }
    }

    private func finishRelease(success: Bool, message: String) {
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters { waiter(success, message) }
    }
}
