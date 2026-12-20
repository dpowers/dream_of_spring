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
    var canUseHelper: Bool { !isRepairing && (serviceStatus == nil || serviceStatus == .enabled) }
    private(set) var hasFailure = false
    private var connectionFailed = false
    private(set) var isRepairing = false
    var canRepair: Bool { connectionFailed && canUseHelper && pending.seconds > 0 && releaseWaiters.isEmpty }
    private let disabled: Bool
    private let transport: Transport?
    private let requestTimeout: Duration
    private let readServiceStatus: (@MainActor () -> SMAppService.Status)?
    private let registerService: @MainActor () throws -> Void
    private let unregisterService: @MainActor () async throws -> Void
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
         requestTimeout: Duration = .seconds(3),
         readServiceStatus: (@MainActor () -> SMAppService.Status)? = nil,
         registerService: @MainActor @escaping () throws -> Void = {
             try SMAppService.daemon(plistName: ClosedLidService.plistName).register()
         },
         unregisterService: @MainActor @escaping () async throws -> Void = {
             try await SMAppService.daemon(plistName: ClosedLidService.plistName).unregister()
         },
         openSettings: @MainActor @escaping () -> Void = { SMAppService.openSystemSettingsLoginItems() }) {
        self.disabled = disabled
        self.transport = transport
        self.requestTimeout = requestTimeout
        // An injected transport only observes registration when the test
        // also supplies a simulated service.
        if transport == nil && readServiceStatus == nil {
            self.readServiceStatus = { SMAppService.daemon(plistName: ClosedLidService.plistName).status }
        } else {
            self.readServiceStatus = readServiceStatus
        }
        self.registerService = registerService
        self.unregisterService = unregisterService
        self.openSettings = openSettings
    }

    /// Registration is part of normal startup, not a second feature permission.
    /// macOS approval is still required for a privileged daemon. Do not repeatedly
    /// register a denied service or open Settings without a user action.
    func prepareSupport() {
        guard !disabled, let readServiceStatus else { return }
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
    /// requirements. Only the explicit repair command or a confirmed menu
    /// action can replace it. Never reset a service awaiting user approval.
    func repairRegistration(atStartup: Bool = false) async {
        guard !disabled, !isRepairing, readServiceStatus != nil else { return }
        refreshSupport()
        guard serviceStatus == .enabled, atStartup ? generation == 0 : canRepair else { return }
        isRepairing = true
        defer { isRepairing = false }
        // A poll may have started a new renewal while the menu was open.
        // Ignore its late reply and leave resumption to a fresh policy check.
        timeoutTask?.cancel()
        inFlight = false
        connection?.invalidate()
        connection = nil
        connectionFailed = false
        message = "Repairing the background helper. Keep the lid open."
        do {
            try await unregisterService()
            serviceStatus = nil
            prepareSupport()
            // macOS can briefly reject registration after unregister completes.
            // Retry once only if the service is still absent.
            if serviceStatus == .notRegistered {
                try await Task.sleep(for: .seconds(1))
                refreshSupport()
                if serviceStatus == .notRegistered { prepareSupport() }
            }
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
        guard !disabled, let readServiceStatus else { return }
        let status = readServiceStatus()
        guard status != serviceStatus else { return }
        serviceStatus = status
        connectionFailed = false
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
        timeoutTask = Task { [weak self, requestTimeout] in
            do { try await Task.sleep(for: requestTimeout) } catch { return }
            self?.complete(ticket: ticket, request: request, success: false, connectionFailed: true,
                detail: request.seconds > 0
                    ? "Keep Awake timed out"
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
            let proxy = connection?.remoteObjectProxyWithErrorHandler { [weak self] error in
                Logger(subsystem: ClosedLidService.name, category: "Setup").error("Helper connection failed: \(String(describing: error), privacy: .public)")
                Task { @MainActor in
                    self?.complete(ticket: ticket, request: request, success: false, connectionFailed: true,
                        detail: request.seconds > 0
                            ? "Can’t reach the Keep Awake helper"
                            : "Can’t reach the helper to confirm that normal sleep is back.")
                }
            } as? ClosedLidServiceProtocol
            proxy?.setLease(seconds: request.seconds, allowOnBattery: request.allowOnBattery, protectBattery: request.protectBattery,
                reserve: request.reserve) { success, detail in
                    Task { @MainActor in reply(success, detail) }
                }
        }
    }

    private func complete(ticket: Int, request: Request, success: Bool, connectionFailed: Bool = false, detail: String) {
        guard inFlight, generation == ticket else { return }
        timeoutTask?.cancel()
        inFlight = false
        // A reply sent before approval was revoked cannot confirm current protection.
        if canUseHelper {
            self.connectionFailed = connectionFailed && request.seconds > 0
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
