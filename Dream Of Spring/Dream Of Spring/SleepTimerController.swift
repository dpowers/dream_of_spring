//
//  SleepTimerController.swift
//  Dream Of Spring
//
import Foundation
import Observation
import OSLog
import ServiceManagement

/// Reads the per-power-source system-sleep timers (unprivileged) and changes
/// them through the privileged helper's fixed `setSleepTimer` operation.
@MainActor @Observable
final class SleepTimerController {
    typealias Reply = @MainActor (Bool, String) -> Void
    typealias Transport = @MainActor (Int, SleepTimerSource, @escaping Reply) -> Void

    private(set) var settings: SleepTimerSettings?
    /// Most recent failure, cleared by the next successful change or once the
    /// requested timer turns out to be set.
    private(set) var failure: String?
    private(set) var isChanging = false
    /// A change can succeed even though its confirmation never arrived.
    private var failedChange: (minutes: Int, source: SleepTimerSource)?
    private let readSettings: @MainActor () -> SleepTimerSettings?
    private let transport: Transport?
    private let readServiceStatus: @MainActor () -> SMAppService.Status
    private var generation = 0
    private let requestTimeout: Duration
    private var timeoutTask: Task<Void, Never>?
    private var connection: NSXPCConnection?

    init(disabled: Bool = EnforcementRuntime.isDisabled,
         readSettings: (@MainActor () -> SleepTimerSettings?)? = nil,
         transport: Transport? = nil,
         requestTimeout: Duration = .seconds(7),
         readServiceStatus: @MainActor @escaping () -> SMAppService.Status = {
             SMAppService.daemon(plistName: ClosedLidService.plistName).status
         }) {
        // A disabled runtime (tests, --disable-sleep-enforcement) must never
        // touch the real power settings unless a fake transport is injected.
        if let readSettings {
            self.readSettings = readSettings
        } else if disabled {
            self.readSettings = { @MainActor in nil }
        } else {
            self.readSettings = { @MainActor in PowerInfo.sleepTimerSettings() }
        }
        if let transport {
            self.transport = transport
        } else if disabled {
            self.transport = { @MainActor _, _, reply in
                reply(false, "Changing sleep timers is disabled in this session")
            }
        } else {
            self.transport = nil
        }
        self.requestTimeout = requestTimeout
        self.readServiceStatus = readServiceStatus
    }

    func refresh() {
        settings = readSettings()
        if let failedChange, settings?.timers[failedChange.source]?.systemMinutes == failedChange.minutes {
            self.failedChange = nil
            failure = nil
        }
    }

    func set(minutes: Int, for source: SleepTimerSource, completion: @escaping @MainActor () -> Void = {}) {
        guard SleepTimerSettings.isValid(minutes: minutes) else { return }
        guard !isChanging else { return }
        if transport == nil {
            let status = readServiceStatus()
            guard status == .enabled else {
                failure = status == .requiresApproval
                    ? "The timer change needed background approval. Try again after approval."
                    : "The helper was unavailable. Reopen Dream Of Spring and try again."
                return
            }
        }
        failure = nil
        failedChange = nil
        isChanging = true
        generation += 1
        let ticket = generation
        let reply: Reply = { [weak self] success, detail in
            guard let self, self.isChanging, self.generation == ticket else { return }
            self.timeoutTask?.cancel()
            self.timeoutTask = nil
            self.connection?.invalidate()
            self.connection = nil
            self.isChanging = false
            self.failure = success ? nil : (detail.isEmpty ? "Could not change the sleep timer" : detail)
            self.failedChange = success ? nil : (minutes, source)
            self.refresh()
            completion()
        }
        timeoutTask = Task { [requestTimeout] in
            do { try await Task.sleep(for: requestTimeout) } catch { return }
            reply(false, "The helper didn’t respond. Check the timer before trying again.")
        }
        if let transport {
            transport(minutes, source, reply)
        } else {
            sendToHelper(minutes: minutes, source: source, reply: reply)
        }
    }

    private func sendToHelper(minutes: Int, source: SleepTimerSource, reply: @escaping Reply) {
        guard let requirement = ClosedLidService.helperRequirement else {
            reply(false, "Use a signed copy of Dream Of Spring to change sleep timers")
            return
        }
        let connection = NSXPCConnection(machServiceName: ClosedLidService.name, options: .privileged)
        self.connection = connection
        connection.setCodeSigningRequirement(requirement)
        connection.remoteObjectInterface = NSXPCInterface(with: ClosedLidServiceProtocol.self)
        connection.resume()
        let proxy = connection.remoteObjectProxyWithErrorHandler { error in
            Logger(subsystem: "art.gardenplanner.dream-of-spring", category: "sleep-timers")
                .error("Sleep timer XPC failed: \(String(describing: error), privacy: .public)")
            Task { @MainActor in
                reply(false, "Couldn’t reach the helper. Check the timer and try again.")
            }
        } as? ClosedLidServiceProtocol
        proxy?.setSleepTimer(minutes: minutes, source: source.rawValue) { success, detail in
            Task { @MainActor in
                reply(success, detail)
            }
        }
    }
}
