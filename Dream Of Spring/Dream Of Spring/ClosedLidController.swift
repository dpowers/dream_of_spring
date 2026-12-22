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

    private var confirmedUntil: TimeInterval = 0
    var isActive: Bool { confirmedUntil > uptime() && pending.seconds > 0 }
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
    private let uptime: @MainActor () -> TimeInterval
    private let normalSleepRestored: @MainActor () -> Bool
    private let readServiceStatus: (@MainActor () -> SMAppService.Status)?
    private let registerService: @MainActor () throws -> Void
    private let unregisterService: @MainActor () async throws -> Void
    private let openSettings: @MainActor () -> Void
    private var serviceStatus: SMAppService.Status?
    private var connection: NSXPCConnection?
    private var generation = 0
    private var inFlight: Request?
    private var sentAt: TimeInterval = 0
    private var queuedAt: TimeInterval?
    private var pending = Request(seconds: 0, allowOnBattery: false, protectBattery: true, reserve: 20)
    private var releaseWaiters: [Reply] = []
    // The watchdog can itself fail to restore sleep. Once the helper confirms
    // a lease or reports a failed release, wait for an explicit restoration.
    private(set) var hasOutstandingLease = false
    private var releaseFailed = false
    private var possiblyActiveUntil: TimeInterval = 0
    private var timeoutTask: Task<Void, Never>?

    private struct Request: Equatable {
        var seconds: Double
        var allowOnBattery: Bool
        var protectBattery: Bool
        var reserve: Double
    }

    init(disabled: Bool = EnforcementRuntime.isDisabled, transport: Transport? = nil,
         // Longer than the helper needs when pmset is slow, first to disable
         // sleep and then to restore it. Giving up sooner undoes a success.
         requestTimeout: Duration = .seconds(7),
         uptime: @MainActor @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         normalSleepRestored: (@MainActor () -> Bool)? = nil,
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
        self.uptime = uptime
        self.normalSleepRestored = normalSleepRestored ?? { transport == nil && PowerInfo.normalSleepRestored() }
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
            if Self.isMissing(readServiceStatus()) { try registerService() }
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

    /// macOS reports either status after a service is removed.
    private static func isMissing(_ status: SMAppService.Status?) -> Bool {
        status == .notRegistered || status == .notFound
    }
    private var registrationIsMissing: Bool { Self.isMissing(serviceStatus) }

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
        discardConnection()
        connectionFailed = false
        message = "Repairing the background helper. Keep the lid open."
        do {
            try await unregisterService()
            serviceStatus = nil
            prepareSupport()
            // macOS can briefly reject registration after unregister completes.
            // Retry once only if the service is still absent.
            if registrationIsMissing {
                try await Task.sleep(for: .seconds(1))
                refreshSupport()
                if registrationIsMissing { prepareSupport() }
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
        let interrupted = inFlight != nil && status != .enabled
        if status != .enabled { discardConnection() }
        hasFailure = status != .enabled && !needsApproval
        if needsApproval {
            message = "Allow Dream Of Spring to run in the background"
        } else if status == .enabled {
            if !isActive { message = "Ready for closed-lid use and sleep timer changes" }
        } else {
            message = "Helper unavailable. Reopen Dream Of Spring from Applications."
        }
        if interrupted && !releaseWaiters.isEmpty {
            finishRelease(success: !needsRelease, message: message)
        }
    }

    /// An unanswered renewal may have taken effect. Its lease expiring isn't
    /// proof that sleep was restored: the helper can stop responding while it
    /// holds the override. Only a confirmation clears `possiblyActiveUntil`.
    private var needsRelease: Bool { hasOutstandingLease || releaseFailed || possiblyActiveUntil > 0 }

    private func discardConnection() {
        if let inFlight, inFlight.seconds > 0 {
            possiblyActiveUntil = uptime() + ClosedLidService.maximumLeaseSeconds
        }
        timeoutTask?.cancel()
        inFlight = nil
        confirmedUntil = 0
        connection?.invalidate()
        connection = nil
    }

    func update(seconds: Double, allowOnBattery: Bool = false, protectBattery: Bool, reserve: Double) {
        queuedAt = inFlight == nil ? nil : uptime()
        pending = Request(seconds: seconds, allowOnBattery: allowOnBattery, protectBattery: protectBattery, reserve: reserve)
        sendPending()
    }

    /// Sleep must wait for restoration of SleepDisabled, rather than racing it.
    func releaseForSleep(_ reply: @escaping Reply) {
        queuedAt = nil
        pending.seconds = 0
        releaseWaiters.append(reply)
        sendPending()
    }

    private func sendPending() {
        refreshSupport()
        guard inFlight == nil else { return }
        // A shorter renewal waiting behind a slow request must not extend
        // the timer or battery deadline by the time spent in the queue.
        if let queuedAt {
            pending.seconds = max(0, pending.seconds - (uptime() - queuedAt))
            self.queuedAt = nil
        }
        if !releaseWaiters.isEmpty { pending.seconds = 0 }
        let request = pending
        if disabled {
            finishRelease(success: true, message: "")
            return
        }
        // Revoking approval can shut down the helper after it restores
        // sleep but before it replies. Only trust a fresh macOS reading
        // once every outstanding lease has had time to expire.
        if request.seconds == 0, possiblyActiveUntil > 0, !canUseHelper || connectionFailed,
           uptime() >= possiblyActiveUntil, normalSleepRestored() {
            hasOutstandingLease = false
            releaseFailed = false
            possiblyActiveUntil = 0
            if canUseHelper {
                connectionFailed = false
                hasFailure = false
                message = "Closed-lid protection released"
            }
        }
        if request.seconds == 0 && !needsRelease {
            finishRelease(success: true, message: "")
            return
        }
        guard canUseHelper else {
            finishRelease(success: !needsRelease, message: message)
            return
        }
        inFlight = request
        sentAt = uptime()
        if request.seconds == 0 { confirmedUntil = 0 }
        generation += 1
        let ticket = generation
        timeoutTask = Task { [weak self, requestTimeout] in
            do { try await Task.sleep(for: requestTimeout) } catch { return }
            self?.complete(ticket: ticket, success: false, connectionFailed: true,
                detail: request.seconds > 0
                    ? "Keep Awake timed out"
                    : "Keep Awake timed out. Couldn’t confirm that normal sleep was restored.")
        }
        let reply: Reply = { [weak self] success, detail in
            self?.complete(ticket: ticket, success: success, detail: detail)
        }
        if let transport {
            transport(request.seconds, request.allowOnBattery, request.protectBattery, request.reserve, reply)
        } else {
            if connection == nil {
                guard let requirement = ClosedLidService.helperRequirement else {
                    complete(ticket: ticket, success: false, connectionFailed: true, detail: "Use a signed copy of Dream Of Spring for closed-lid protection")
                    return
                }
                let client = NSXPCConnection(machServiceName: ClosedLidService.name, options: .privileged)
                client.setCodeSigningRequirement(requirement)
                client.remoteObjectInterface = NSXPCInterface(with: ClosedLidServiceProtocol.self)
                client.invalidationHandler = { [weak self, weak client] in
                    Task { @MainActor in
                        guard let self, let client, self.connection === client else { return }
                        self.connectionLost()
                    }
                }
                client.interruptionHandler = client.invalidationHandler
                connection = client
                client.resume()
            }
            let proxy = connection?.remoteObjectProxyWithErrorHandler { [weak self] error in
                Logger(subsystem: ClosedLidService.name, category: "Setup").error("Helper connection failed: \(String(describing: error), privacy: .public)")
                Task { @MainActor in
                    guard let self, self.generation == ticket, self.inFlight != nil else { return }
                    self.connectionLost()
                }
            } as? ClosedLidServiceProtocol
            proxy?.setLease(seconds: request.seconds, allowOnBattery: request.allowOnBattery, protectBattery: request.protectBattery,
                reserve: request.reserve) { success, detail in
                    Task { @MainActor in reply(success, detail) }
                }
        }
    }

    private func connectionLost() {
        if let inFlight {
            complete(ticket: generation, success: false, connectionFailed: true,
                     detail: inFlight.seconds > 0 ? "Can’t reach the Keep Awake helper"
                        : "Can’t reach the helper to confirm that normal sleep is back.")
        } else {
            discardConnection()
            if pending.seconds > 0 {
                connectionFailed = true
                hasFailure = true
                message = "Can’t reach the Keep Awake helper"
            }
        }
    }

    private func complete(ticket: Int, success: Bool, connectionFailed: Bool = false, detail: String) {
        guard let request = inFlight, generation == ticket else { return }
        timeoutTask?.cancel()
        inFlight = nil
        if request.seconds > 0 {
            // An unanswered request might have reached the helper just before
            // timeout. Give its watchdog a full lease from that point.
            possiblyActiveUntil = uptime() + ClosedLidService.maximumLeaseSeconds
            if success { hasOutstandingLease = true }
        } else if success {
            hasOutstandingLease = false
            releaseFailed = false
            possiblyActiveUntil = 0
        } else if !connectionFailed {
            releaseFailed = true
        }
        // Never show protection beyond the earliest possible expiry, even
        // when a very short renewal is acknowledged late.
        confirmedUntil = success && request.seconds > 0 ? sentAt + min(request.seconds, ClosedLidService.maximumLeaseSeconds) : 0
        if canUseHelper {
            self.connectionFailed = connectionFailed
            hasFailure = !success
            if !success { message = detail }
            else if request.seconds == 0 { message = "Closed-lid protection released" }
            else { message = isActive ? "Closed-lid protection active" : "Waiting for closed-lid protection" }
        }
        if !success {
            connection?.invalidate()
            connection = nil
        }
        if request.seconds == 0 {
            finishRelease(success: success, message: detail)
            // A waiter can synchronously re-evaluate policy and send a newer
            // request. Do not dispatch it a second time on return.
            guard generation == ticket else { return }
        }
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
