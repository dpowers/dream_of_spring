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

    @Test func repairRetriesTransientRegistrationFailureOnce() async {
        var status = SMAppService.Status.enabled
        var attempts = 0
        let controller = ClosedLidController(disabled: false, readServiceStatus: { status },
            registerService: {
                attempts += 1
                if attempts == 1 { throw NSError(domain: SMAppServiceErrorDomain, code: 1) }
                status = .enabled
            }, unregisterService: { status = .notRegistered })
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
