//
//  PowerSafetyReadings.swift
//  Dream Of Spring
//
import Foundation
import IOKit
import IOKit.ps
import CoreGraphics

/// Also compiled into the helper so a stalled GUI cannot bypass battery protection.
nonisolated enum PowerSafetyReadings {
    /// The flag the kernel is using. `pmset -g` shows the saved preference
    /// instead, and starting a process can time out on a busy Mac. The kernel
    /// has no property until the flag is first set.
    static func sleepDisabled() -> Bool? { rootDomainFlag("SleepDisabled", defaultValue: false) }

    static func lidIsClosed() -> Bool? { rootDomainFlag("AppleClamshellState") }

    /// Whether macOS would sleep on a lid close, ignoring `SleepDisabled`. The
    /// kernel updates this when the lid moves or the power source changes, but
    /// not reliably when a display is connected or disconnected.
    static func closingLidCausesSleep() -> Bool? { rootDomainFlag("AppleClamshellCausesSleep") }

    private static func rootDomainFlag(_ key: String, defaultValue: Bool? = nil) -> Bool? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let value = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0) else { return defaultValue }
        return value.takeRetainedValue() as? Bool
    }

    static func humanActivity() -> (count: UInt64, idle: TimeInterval) {
        let types: [CGEventType] = [.keyDown, .keyUp, .flagsChanged, .mouseMoved,
            .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
            .otherMouseDown, .otherMouseUp, .leftMouseDragged, .rightMouseDragged,
            .otherMouseDragged, .scrollWheel, .tabletPointer, .tabletProximity]
        let count = types.reduce(UInt64(0)) {
            $0 + UInt64(CGEventSource.counterForEventType(.hidSystemState, eventType: $1))
        }
        let idle = types.map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }.min() ?? 0
        return (count, idle)
    }

    /// `HIDIdleTime` from the registry; readable without a window-server session.
    static func hidIdleSeconds() -> TimeInterval? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let prop = IORegistryEntryCreateCFProperty(service, "HIDIdleTime" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue(),
              let nanoseconds = (prop as? NSNumber)?.int64Value else { return nil }
        return TimeInterval(nanoseconds) / 1_000_000_000
    }

    /// The root helper has no GUI session, where the event-state table may
    /// not be readable. An all-zero count means no counter at all, so fall
    /// back to the registry idle time rather than a last-input time that can
    /// never advance.
    static func daemonActivity(count: UInt64, eventIdle: TimeInterval,
                               registryIdle: TimeInterval?) -> (count: UInt64?, idle: TimeInterval) {
        count == 0 ? (nil, registryIdle ?? eventIdle) : (count, eventIdle)
    }

    static func batteryState() -> BatteryState? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let providing = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef]
        else { return nil }
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  description["Type"] as? String == "InternalBattery",
                  description["Is Present"] as? Bool == true,
                  let current = description["Current Capacity"] as? NSNumber,
                  let maximum = description["Max Capacity"] as? NSNumber else { continue }
            return BatteryState.validated(currentCapacity: current.doubleValue,
                maxCapacity: maximum.doubleValue, isOnBatteryPower: providing as String == "Battery Power")
        }
        return nil
    }
}
