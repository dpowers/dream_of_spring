//
//  main.swift
//  Dream Of Spring Lid Helper
//
import Foundation
import IOKit.pwr_mgt
import SystemConfiguration
import os

private let logger = Logger(subsystem: "art.gardenplanner.dream-of-spring", category: "lid-helper")
private let queue = DispatchQueue(label: "art.gardenplanner.dream-of-spring.lid-helper")
private let journalDirectory = URL(fileURLWithPath: "/var/db/art.gardenplanner.Dream-Of-Spring", isDirectory: true)
private let journalURL = journalDirectory.appendingPathComponent("closed-lid-owned")

/// Only fixed pmset operations are allowed. A stalled subprocess cannot stall
/// the lease watchdog indefinitely. No commands or paths come from XPC clients.
private func pmset(_ arguments: [String]) -> String? {
    switch BoundedCommand.run("/usr/bin/pmset", arguments) {
    case .success(let output):
        return output
    case .failure(let failure):
        logger.error("pmset \(arguments.joined(separator: " "), privacy: .public) \(failure.description, privacy: .public)")
        return nil
    }
}

/// pmset saves a preference, which powerd applies to the kernel shortly after.
/// Wait for that, because only the kernel's flag decides whether the Mac sleeps.
private func writeDisabled(_ disabled: Bool) -> Bool {
    guard pmset(["-a", "disablesleep", disabled ? "1" : "0"]) != nil else { return false }
    let deadline = ProcessInfo.processInfo.systemUptime + 1
    while PowerSafetyReadings.sleepDisabled() != disabled, ProcessInfo.processInfo.systemUptime < deadline {
        usleep(10_000)
    }
    return true
}

private func journal(_ owned: Bool) -> Bool {
    do {
        if owned {
            try FileManager.default.createDirectory(at: journalDirectory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            let attributes = try FileManager.default.attributesOfItem(atPath: journalDirectory.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory,
                  (attributes[.ownerAccountID] as? NSNumber)?.intValue == 0 else { return false }
            try Data("restore-sleep-on-restart\n".utf8).write(to: journalURL, options: .atomic)
            let file = try FileHandle(forWritingTo: journalURL)
            try file.synchronize()
            try file.close()
            let directory = open(journalDirectory.path, O_RDONLY | O_DIRECTORY)
            guard directory >= 0 else { return false }
            defer { close(directory) }
            guard fsync(directory) == 0 else { return false }
        } else if FileManager.default.fileExists(atPath: journalURL.path) {
            try FileManager.default.removeItem(at: journalURL)
        }
        return true
    } catch { return false }
}

/// The running binary's path, captured at launch while it still exists on disk.
private func executablePath() -> String? {
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
    guard proc_pidpath(getpid(), &buffer, UInt32(buffer.count)) > 0 else { return nil }
    return String(cString: buffer)
}

/// A connection can outlive the console session that opened it (fast user
/// switching). Recheck the UID when applying changes and during the lease.
private struct ClientID: Equatable {
    let uid: uid_t
    private let token = UUID()

    var isConsoleUser: Bool {
        var consoleUID: uid_t = 0
        return SCDynamicStoreCopyConsoleUser(nil, &consoleUID, nil) != nil
            && consoleUID != 0 && uid == consoleUID
    }
}

private final class Guardian {
    let lease = ClosedLidLease(recovering: FileManager.default.fileExists(atPath: journalURL.path),
        readDisabled: PowerSafetyReadings.sleepDisabled, writeDisabled: writeDisabled, journal: journal)
    var owner: ClientID?
    private(set) var isStopping = false
    var allowOnBattery = false
    var protectBattery = true
    var reserve = 20.0
    var protection = BatteryProtection()
    var lastExternalPowerAt: TimeInterval?
    let path: String?
    var updates: HelperUpdateMonitor?
    /// At one attempt a second, about half a minute of failed restorations.
    private static let maximumFailedRestorations = 30

    init() {
        path = executablePath()
        updates = path.flatMap(ExecutableIdentity.read).map(HelperUpdateMonitor.init)
    }

    var now: TimeInterval { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000 }

    func protectionIssue() -> String? {
        let battery = PowerSafetyReadings.batteryState()
        let events = PowerSafetyReadings.humanActivity()
        let human = PowerSafetyReadings.daemonActivity(count: events.count, eventIdle: events.idle,
            registryIdle: PowerSafetyReadings.hidIdleSeconds())
        protection.update(battery: battery, idle: human.idle, inputCount: human.count,
            now: now, enabled: protectBattery, reserve: reserve)
        guard let battery else { return "Keep Awake needs a battery reading." }
        guard PowerSafetyReadings.lidIsClosed() != nil else { return "Keep Awake can’t detect the lid position." }
        guard ProcessInfo.processInfo.thermalState != .critical else { return "Keep Awake stopped. Let your Mac cool down." }
        // Don't release just because the power source changed. macOS checks a
        // closed lid when a charger is connected, and any gap until the next
        // renewal would put a protected Mac to sleep.
        if !battery.isOnBatteryPower { lastExternalPowerAt = now }
        let lostPowerJustNow = lastExternalPowerAt.map { now - $0 < ClosedLidService.helperPowerLossGraceSeconds } ?? false
        guard allowOnBattery || lostPowerJustNow else { return "Connect power to use Keep Awake with this app." }
        guard !battery.isTooLowForKeepAwake else { return "The battery is too low for Keep Awake. Connect power." }
        guard protection.plan?.remainingSeconds != 0 else { return "Battery protection stopped Keep Awake." }
        return nil
    }

    func update(client: ClientID, seconds: Double, receivedAt: TimeInterval,
                allowOnBattery: Bool, protectBattery: Bool, reserve: Double,
                reply: @escaping (Bool, String) -> Void) {
        guard owner == nil || owner == client else {
            reply(false, "Another copy of Dream Of Spring controls Keep Awake. Quit the other copy.")
            return
        }
        if seconds == 0 {
            let success = release()
            reply(success, lease.error)
            return
        }
        guard !isStopping, client.isConsoleUser, seconds.isFinite, seconds > 0 else {
            reply(false, release() ? "Keep Awake isn’t available in this session." : lease.error)
            return
        }
        self.allowOnBattery = allowOnBattery
        self.protectBattery = protectBattery
        self.reserve = reserve.isFinite ? min(30, max(15, reserve)) : 20
        if let issue = protectionIssue() {
            reply(false, release() ? issue : lease.error)
            return
        }
        let start = now
        let duration = ClosedLidLease.remainingDuration(seconds: seconds, receivedAt: receivedAt,
            now: start, batteryRemaining: protection.plan?.remainingSeconds)
        let success = lease.renew(seconds: duration, now: start, permitted: true, clock: { self.now })
        owner = success ? client : nil
        reply(success, lease.error)
    }

    @discardableResult
    private func release() -> Bool {
        // Only an active lease belongs to a connection. Failed cleanup is
        // the helper's responsibility and may be retried by a new client.
        owner = nil
        return lease.release()
    }

    func disconnect(_ client: ClientID) {
        if owner == client { release() }
    }

    func stop() {
        isStopping = true
        if release() { exit(EXIT_SUCCESS) }
        logger.error("Waiting for system sleep restoration before exiting")
    }

    func tick() {
        if isStopping { stop(); return }
        restartIfUpdated()
        guard lease.ownsOverride else { return }
        let permitted = owner?.isConsoleUser == true && protectionIssue() == nil
        if !lease.expire(now: now, permitted: permitted) {
            owner = nil
            logger.error("Sleep recovery failed: \(self.lease.error, privacy: .public)")
            restartIfRestorationKeepsFailing()
        }
        if !lease.ownsOverride { owner = nil }
    }

    /// The cause may be this process rather than macOS, such as running out of
    /// file descriptors. The journal remains, so KeepAlive starts a new helper
    /// that restores sleep before doing anything else.
    private func restartIfRestorationKeepsFailing() {
        guard lease.failedRestorations >= Self.maximumFailedRestorations else { return }
        logger.fault("Restarting the helper after \(self.lease.failedRestorations, privacy: .public) failed attempts to restore sleep")
        exit(EXIT_FAILURE)
    }

    /// Installing a new app replaces this file, but launchd keeps the old
    /// process alive. Exit so KeepAlive starts the update. A failed restore
    /// leaves the journal in place, so the new helper's startup recovery
    /// retries it; waiting here could strand an old helper indefinitely.
    private func restartIfUpdated() {
        guard let path, updates?.observe(ExecutableIdentity.read(path: path)) == true else { return }
        if !lease.release() {
            logger.error("Exiting for helper update before sleep was restored; the new helper will recover: \(self.lease.error, privacy: .public)")
        }
        logger.notice("Helper executable was updated; exiting so launchd starts the new version")
        exit(EXIT_SUCCESS)
    }
}

private final class Client: NSObject, ClosedLidServiceProtocol {
    let id: ClientID
    let guardian: Guardian
    init(id: ClientID, guardian: Guardian) {
        self.id = id
        self.guardian = guardian
    }

    func setLease(seconds: Double, allowOnBattery: Bool, protectBattery: Bool, reserve: Double,
                  reply: @escaping (Bool, String) -> Void) {
        let receivedAt = guardian.now
        queue.async { [self] in
            guardian.update(client: id, seconds: seconds, receivedAt: receivedAt,
                allowOnBattery: allowOnBattery, protectBattery: protectBattery, reserve: reserve, reply: reply)
        }
    }

    func setSleepTimer(minutes: Int, source: Int, reply: @escaping (Bool, String) -> Void) {
        queue.async { [self] in
            guard !guardian.isStopping, id.isConsoleUser,
                  let source = SleepTimerSource(rawValue: source),
                  let arguments = SleepTimerSettings.pmsetArguments(minutes: minutes, source: source) else {
                reply(false, "Invalid sleep timer request")
                return
            }
            guard pmset(arguments) != nil else {
                reply(false, "Couldn’t set the sleep timer. Check its value and try again.")
                return
            }
            guard let output = pmset(["-g", "custom"]),
                  SleepTimerSettings.parse(custom: output)?.timers[source]?.systemMinutes == minutes else {
                reply(false, "Couldn’t verify the new sleep timer. Check its value and try again.")
                return
            }
            logger.notice("Set \(source.label, privacy: .public) sleep timer to \(minutes, privacy: .public) min")
            reply(true, "")
        }
    }
}

private final class Listener: NSObject, NSXPCListenerDelegate {
    let guardian: Guardian
    init(_ guardian: Guardian) { self.guardian = guardian }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        let id = ClientID(uid: connection.effectiveUserIdentifier)
        guard id.isConsoleUser, let requirement = ClosedLidService.appRequirement else { return false }
        connection.setCodeSigningRequirement(requirement)
        let client = Client(id: id, guardian: guardian)
        connection.exportedInterface = NSXPCInterface(with: ClosedLidServiceProtocol.self)
        connection.exportedObject = client
        connection.invalidationHandler = { queue.async { client.guardian.disconnect(client.id) } }
        connection.interruptionHandler = connection.invalidationHandler
        connection.resume()
        return true
    }
}

guard geteuid() == 0 else { exit(EXIT_FAILURE) }
private let guardian = Guardian()
// Restore any journaled override before accepting new work, including after reboot.
queue.sync { _ = guardian.lease.release() }
private let delegate = Listener(guardian)
let listener = NSXPCListener(machServiceName: ClosedLidService.name)
guard let requirement = ClosedLidService.appRequirement else { exit(EXIT_FAILURE) }
listener.setConnectionCodeSigningRequirement(requirement)
listener.delegate = delegate
listener.resume()
let timer = DispatchSource.makeTimerSource(queue: queue)
timer.schedule(deadline: .now(), repeating: 1)
timer.setEventHandler { guardian.tick() }
timer.resume()
signal(SIGTERM, SIG_IGN)
signal(SIGINT, SIG_IGN)
let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)
let interruption = DispatchSource.makeSignalSource(signal: SIGINT, queue: queue)
for source in [termination, interruption] {
    source.setEventHandler { guardian.stop() }
    source.resume()
}
dispatchMain()
