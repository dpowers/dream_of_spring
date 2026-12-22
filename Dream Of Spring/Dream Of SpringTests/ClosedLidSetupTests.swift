//
//  ClosedLidSetupTests.swift
//  Dream Of SpringTests
//
import ServiceManagement
import Foundation
import Testing
@testable import Dream_Of_Spring

@MainActor
struct ClosedLidSetupTests {
    @Test(arguments: [SMAppService.Status.notRegistered, .notFound])
    func startupRegistersWithoutOpeningSettingsAndPicksUpApprovalWhileIdle(initialStatus: SMAppService.Status) {
        var status = initialStatus
        var registrations = 0
        var settingsOpens = 0
        let controller = ClosedLidController(disabled: false,
            readServiceStatus: { status },
            registerService: { registrations += 1; status = .requiresApproval },
            openSettings: { settingsOpens += 1 })
        controller.prepareSupport()
        #expect(registrations == 1)
        #expect(controller.needsApproval)
        #expect(settingsOpens == 0)
        controller.prepareSupport()
        #expect(registrations == 1, "Do not repeatedly register a service awaiting OS approval")
        controller.openApprovalSettings()
        #expect(settingsOpens == 1)
        status = .enabled
        controller.update(seconds: 0, protectBattery: true, reserve: 20)
        #expect(!controller.needsApproval)
        #expect(!controller.hasFailure)
        #expect(controller.message.hasPrefix("Ready"))
        #expect(!controller.isActive, "Automatic setup alone must never prevent sleep")
    }

    @Test func approvedServiceNeedsNoExtraActivationAndRevocationIsVisible() {
        @MainActor final class Service { var status = SMAppService.Status.enabled }
        let service = Service()
        var registrations = 0
        let controller = ClosedLidController(disabled: false,
            readServiceStatus: { service.status }, registerService: { registrations += 1 })
        controller.prepareSupport()
        #expect(registrations == 0)
        #expect(controller.message.hasPrefix("Ready"))
        service.status = .requiresApproval
        controller.update(seconds: 0, protectBattery: true, reserve: 20)
        #expect(controller.needsApproval)
    }

    @Test func registrationAwaitingApprovalIsNotShownAsSetupFailure() {
        var status = SMAppService.Status.notFound
        let controller = ClosedLidController(disabled: false,
            readServiceStatus: { status }, registerService: {
                status = .requiresApproval
                throw NSError(domain: SMAppServiceErrorDomain, code: 1)
            })
        controller.prepareSupport()
        #expect(controller.needsApproval)
        #expect(!controller.hasFailure)
        #expect(controller.message == "Allow Dream Of Spring to run in the background")
    }

    @Test func explicitRepairRemovesStaleRegistrationBeforeNormalSetup() async {
        var status = SMAppService.Status.enabled
        var calls: [String] = []
        let controller = ClosedLidController(disabled: false,
            readServiceStatus: { status }, registerService: {
                calls.append("register")
                status = .requiresApproval
            }, unregisterService: {
                calls.append("unregister")
                status = .notRegistered
            })
        await controller.repairRegistration(atStartup: true)
        controller.prepareSupport()
        #expect(calls == ["unregister", "register"])
        #expect(controller.needsApproval)
        #expect(!controller.hasFailure)
        #expect(!controller.isActive)
        await controller.repairRegistration(atStartup: true)
        #expect(calls == ["unregister", "register"], "Must respect pending approval")
    }

    @Test(arguments: [SMAppService.Status.notRegistered, .notFound])
    func repairRetriesTransientRegistrationFailureOnce(removedStatus: SMAppService.Status) async {
        var status = SMAppService.Status.enabled
        var attempts = 0
        let controller = ClosedLidController(disabled: false, readServiceStatus: { status },
            registerService: {
                attempts += 1
                if attempts == 1 { throw NSError(domain: SMAppServiceErrorDomain, code: 1) }
                status = .enabled
            }, unregisterService: { status = removedStatus })
        await controller.repairRegistration(atStartup: true)
        #expect(attempts == 2)
        #expect(controller.canUseHelper)
        #expect(!controller.hasFailure)
        #expect(!controller.isActive)
    }

    @Test func failedRepairKeepsTheRegistrationAndReportsTheError() async {
        let controller = ClosedLidController(disabled: false, readServiceStatus: { .enabled },
            registerService: { Issue.record("Must not register twice") },
            unregisterService: { throw NSError(domain: SMAppServiceErrorDomain, code: 1) })
        await controller.repairRegistration(atStartup: true)
        controller.prepareSupport()
        #expect(controller.hasFailure)
        #expect(controller.message.contains("repair"))
    }

    @MainActor private final class Clock { var now = 0.0 }

    @Test func revokedHelperRequiresIndependentConfirmationAfterExpiry() {
        @MainActor final class Service {
            var status = SMAppService.Status.enabled
            var restored = false
            var reads = 0
        }
        let service = Service()
        let clock = Clock()
        let controller = ClosedLidController(disabled: false,
            transport: { _, _, _, _, reply in reply(true, "") }, uptime: { clock.now },
            normalSleepRestored: { service.reads += 1; return service.restored },
            readServiceStatus: { service.status })
        controller.update(seconds: 10, protectBattery: true, reserve: 20)
        service.status = .requiresApproval
        controller.refreshSupport()
        var results: [Bool] = []
        controller.releaseForSleep { success, _ in results.append(success) }
        #expect(service.reads == 0)
        clock.now = 11
        controller.releaseForSleep { success, _ in results.append(success) }
        #expect(controller.hasOutstandingLease)
        service.restored = true
        controller.releaseForSleep { success, _ in results.append(success) }
        #expect(results == [false, false, true])
        #expect(!controller.hasOutstandingLease)
        #expect(controller.needsApproval)
    }

    @Test func revokedServiceCannotConfirmProtectionAfterReapproval() throws {
        @MainActor final class Service { var status = SMAppService.Status.enabled }
        let service = Service()
        var replies: [ClosedLidController.Reply] = []
        let controller = ClosedLidController(disabled: false,
            transport: { _, _, _, _, reply in replies.append(reply) },
            readServiceStatus: { service.status })
        controller.update(seconds: 10, protectBattery: true, reserve: 20)
        service.status = .requiresApproval
        controller.refreshSupport()
        service.status = .enabled
        controller.update(seconds: 10, protectBattery: true, reserve: 20)
        try #require(replies.count == 2)
        replies[0](true, "")
        #expect(!controller.isActive)
        #expect(!controller.hasOutstandingLease)
        replies[1](true, "")
        #expect(controller.isActive)
        #expect(controller.hasOutstandingLease)
    }

    @Test func cancelledTimeoutClearsOnceNormalSleepIsVerified() async throws {
        let clock = Clock()
        var reads = 0
        let controller = ClosedLidController(disabled: false, transport: { _, _, _, _, _ in },
            requestTimeout: .zero, uptime: { clock.now },
            normalSleepRestored: { reads += 1; return true })
        controller.update(seconds: 10, protectBattery: true, reserve: 20)
        for _ in 0..<100 {
            if controller.hasFailure { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(controller.hasFailure)
        clock.now = 11
        controller.update(seconds: 0, protectBattery: true, reserve: 20)
        #expect(!controller.hasFailure)
        #expect(!controller.isActive)
        controller.update(seconds: 0, protectBattery: true, reserve: 20)
        #expect(reads == 1)
    }

    /// Regression: an unanswered renewal can still have taken effect. Waiting
    /// out the lease isn't proof, because a stuck helper never restores sleep.
    @Test func unansweredRenewalNeedsConfirmationHoweverLongAgo() async throws {
        let clock = Clock()
        var requests: [Double] = []
        let controller = ClosedLidController(disabled: false, transport: { seconds, _, _, _, _ in requests.append(seconds) },
            requestTimeout: .milliseconds(1), uptime: { clock.now }, normalSleepRestored: { false })
        controller.update(seconds: 10, protectBattery: true, reserve: 20)
        for _ in 0..<200 where !controller.hasFailure { try await Task.sleep(for: .milliseconds(10)) }
        try #require(controller.hasFailure)
        #expect(!controller.hasOutstandingLease)
        clock.now = 60
        var result: Bool?
        controller.releaseForSleep { success, _ in result = success }
        #expect(requests == [10, 0])
        for _ in 0..<200 where result == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(result == false)
    }

    @Test func failedRestorationStillNeedsAcknowledgmentAfterLeaseExpires() {
        let clock = Clock()
        var requests: [Double] = []
        let controller = ClosedLidController(disabled: false, transport: { seconds, _, _, _, reply in
            requests.append(seconds)
            reply(requests.count != 2, "Couldn’t restore normal sleep")
        }, uptime: { clock.now })
        controller.update(seconds: 10, protectBattery: true, reserve: 20)
        controller.update(seconds: 0, protectBattery: true, reserve: 20)
        #expect(controller.hasFailure)
        clock.now = 30
        #expect(!controller.isActive)
        #expect(controller.hasOutstandingLease)
        var result: Bool?
        controller.releaseForSleep { success, _ in result = success }
        #expect(requests == [10, 0, 0])
        #expect(result == true)
        #expect(!controller.hasOutstandingLease)
        #expect(!controller.hasFailure)
        controller.update(seconds: 0, protectBattery: true, reserve: 20)
        #expect(requests.count == 3)
    }

    @Test func releaseWaiterCanStartExactlyOneNewRequest() {
        var requests: [Double] = []
        let controller = ClosedLidController(disabled: false, transport: { seconds, _, _, _, reply in
            requests.append(seconds)
            reply(true, "")
        })
        controller.update(seconds: 10, protectBattery: true, reserve: 20)
        controller.releaseForSleep { _, _ in
            controller.update(seconds: 5, protectBattery: true, reserve: 20)
        }
        #expect(requests == [10, 0, 5])
    }

    @Test(arguments: [0.5, 1.5])
    func queuedRenewalsRespectTheOriginalDeadline(delay: Double) throws {
        let clock = Clock()
        var requests: [Double] = []
        var replies: [ClosedLidController.Reply] = []
        let controller = ClosedLidController(disabled: false, transport: { seconds, _, _, _, reply in
            requests.append(seconds)
            replies.append(reply)
        }, uptime: { clock.now })
        controller.update(seconds: 2, protectBattery: true, reserve: 20)
        clock.now = 1
        controller.update(seconds: 1, protectBattery: true, reserve: 20)
        clock.now += delay
        try #require(replies.count == 1)
        replies[0](true, "")
        #expect(requests == [2, max(0, 1 - delay)])
        try #require(replies.count == 2)
        clock.now = 3
        replies[1](true, "")
        #expect(!controller.isActive, "An expired lease cannot confirm protection")
    }

    @Test func disabledRuntimeNeverRegistersOrOpensSettings() async {
        var operations = 0
        let controller = ClosedLidController(disabled: true,
            readServiceStatus: { operations += 1; return .notRegistered },
            registerService: { operations += 1 }, unregisterService: { operations += 1 },
            openSettings: { operations += 1 })
        await controller.repairRegistration(atStartup: true)
        controller.prepareSupport()
        controller.update(seconds: 0, protectBattery: true, reserve: 20)
        controller.openApprovalSettings()
        #expect(operations == 0)
    }
}
