//
//  TestSensors.swift
//  Dream Of SpringTests
//
import Foundation
@testable import Dream_Of_Spring

/// Mutable sensor state stays on the same actor as the injected closures.
@MainActor final class TestSensors {
    var inputs: EnforcerReadings
    var uptime: TimeInterval = 0
    var sleepCalls = 0
    var idleTimerRestarts = 0

    init(_ inputs: EnforcerReadings) { self.inputs = inputs }
}

/// Preferences that exist only in memory. A named suite would leave a file in
/// ~/Library/Preferences for every test, and the standard defaults belong to
/// the installed app, which shares this test host's bundle ID.
nonisolated final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private var values: [String: Any] = [:]

    init() { super.init(suiteName: nil)! }

    override func object(forKey key: String) -> Any? { values[key] }
    override func data(forKey key: String) -> Data? { values[key] as? Data }
    override func double(forKey key: String) -> Double { (values[key] as? NSNumber)?.doubleValue ?? 0 }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func set(_ value: Bool, forKey key: String) { values[key] = value }
    override func set(_ value: Double, forKey key: String) { values[key] = value }
    override func removeObject(forKey key: String) { values[key] = nil }
}

extension BatteryPreferences {
    static func isolated() -> BatteryPreferences { BatteryPreferences(defaults: MemoryDefaults()) }
}

extension ClosedLidPreferences {
    static func isolated() -> ClosedLidPreferences { ClosedLidPreferences(defaults: MemoryDefaults()) }
}
