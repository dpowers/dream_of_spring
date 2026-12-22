import Foundation
import IOKit
import IOKit.pwr_mgt
import SystemConfiguration
import IOKit.ps
import AppKit
import Darwin
import os

nonisolated enum AppIdentifier: Hashable, Codable, Sendable {
    case bundleID(String)
    case processName(String)
    case executablePath(String)
}

extension AppIdentifier {
    /// Best-effort display name. For a `.bundleID`, prefers a running-app's
    /// localized name, falls back to a Launch Services bundle lookup, then
    /// finally the bundle ID itself.
    @MainActor
    var displayName: String {
        switch self {
        case .processName(let name):
            return name
        case .executablePath(let path):
            return URL(filePath: path).lastPathComponent
        case .bundleID(let bid):
            for app in NSWorkspace.shared.runningApplications where app.bundleIdentifier == bid {
                if let n = app.localizedName { return n }
            }
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid),
               let bundle = Bundle(url: url) {
                let candidates: [String?] = [
                    bundle.localizedInfoDictionary?["CFBundleDisplayName"] as? String,
                    bundle.infoDictionary?["CFBundleDisplayName"] as? String,
                    bundle.localizedInfoDictionary?["CFBundleName"] as? String,
                    bundle.infoDictionary?["CFBundleName"] as? String
                ]
                if let n = candidates.compactMap({ $0 }).first { return n }
            }
            return bid
        }
    }
}

struct Blocker: Identifiable, Hashable, Sendable {
    let id = UUID()
    let pid: pid_t
    let identifier: AppIdentifier
    let displayName: String
    let reason: String
    var alternateIdentifiers: [AppIdentifier] = []
    var assertionType: String = "PreventUserIdleSystemSleep"
    var participatesInEnforcement = true
    /// coreaudiod asserts this while the app has audio open. The app didn't
    /// ask, so it doesn't qualify for closed-lid protection.
    var isAssertedByAudioDaemon = false
    /// The process this program asserts for has a row of its own.
    var duplicatesClient = false

    var requestsSystemSleepPrevention: Bool {
        !isAssertedByAudioDaemon && ClosedLidPolicy.isSystemAssertion(assertionType)
    }
    /// macOS holds these while it prepares an update. Sleep would interrupt it.
    var isForMacOSUpdate: Bool {
        reason.contains("SoftwareUpdateNotificationManager") || reason.contains("BootPolicy transaction")
    }
    /// Whether any saved permission could change what happens.
    var acceptsPolicy: Bool {
        if case .bundleID = identifier { return true }
        return requestsSystemSleepPrevention
    }

    /// Retain policies saved for helper bundle IDs before owner resolution.
    var policyIdentifiers: [AppIdentifier] { [identifier] + alternateIdentifiers }
}

enum PowerInfo {
    private static let logger = Logger(subsystem: "art.gardenplanner.dream-of-spring", category: "power-info")

    private static let assertionTypeKey = "AssertType"
    private static let assertionLevelKey = "AssertLevel"
    private static let assertionNameKey = "AssertName"
    nonisolated private static let onBehalfOfPIDKey = "AssertionOnBehalfOfPID"

    /// Parts of macOS and Dream Of Spring that never get standalone rows.
    private static let ignoredStandaloneNames: Set<String> = [
        "powerd", "WindowServer", "loginwindow", "DreamOfSpringLidHelper"
    ]
    /// Holds assertions for whichever app has audio open.
    private static let audioDaemonName = "coreaudiod"

    /// The process a daemon holds an assertion for, if it isn't the daemon.
    nonisolated static func clientPID(of assertion: [String: Any], ownerPID: pid_t) -> pid_t? {
        guard let client = (assertion[onBehalfOfPIDKey] as? NSNumber)?.int32Value,
              client > 0, client != ownerPID else { return nil }
        return client
    }

    /// An assertion a standalone program holds for another process usually
    /// repeats that process's own row. Mark those, but keep them: the program
    /// can have a closed-lid permission that the other process doesn't. Some
    /// clients assert nothing themselves (`caffeinate -w`, or an app that only
    /// has audio open), and leaving them out would claim nothing blocks sleep.
    ///
    /// On battery power macOS ignores `PreventSystemSleep`, so those rows
    /// represent nothing and are left out.
    nonisolated static func markingDuplicates(_ rows: [(blocker: Blocker, client: pid_t?)], onBatteryPower: Bool = false) -> [Blocker] {
        let rows = rows.filter { !(onBatteryPower && $0.blocker.assertionType == unenforcedType) }
        let direct = rows.filter { $0.client == nil && !$0.blocker.isAssertedByAudioDaemon }.map(\.blocker)
        let listedPIDs = Set(direct.map(\.pid))
        // Apps often play audio from a helper process of their own. A row that
        // is only informational must not hide audio that is enforced.
        var listed = Dictionary(grouping: direct, by: \.participatesInEnforcement).mapValues { Set($0.map(\.identifier)) }
        return rows.compactMap { row in
            var blocker = row.blocker
            if blocker.isAssertedByAudioDaemon {
                return listed[blocker.participatesInEnforcement, default: []].insert(blocker.identifier).inserted ? blocker : nil
            }
            blocker.duplicatesClient = row.client.map(listedPIDs.contains) ?? false
            return blocker
        }
    }

    /// All assertion type strings that prevent the kind of sleep we care about.
    /// `NoIdleSleepAssertion` / `NoDisplaySleepAssertion` are the older
    /// (Chromium-era) aliases for the `PreventUserIdle…Sleep` types — the
    /// IOKit headers preserve both, and Vivaldi/Chrome still use the former.
    /// Display-sleep assertions count too: when the display is held awake,
    /// `powerd` registers a coordinating system-sleep assertion, so the chain
    /// transitively prevents sleep.
    private static let sleepBlockingTypes: Set<String> = [
        "PreventUserIdleSystemSleep",
        "NoIdleSleepAssertion",
        "PreventUserIdleDisplaySleep",
        "NoDisplaySleepAssertion"
    ]
    /// Listed but not enforced: a sleep request can fail while it's held.
    nonisolated static let unenforcedType = "PreventSystemSleep"

    /// Hardware event state excludes ordinary session-posted synthetic input.
    /// Counts avoid interpreting power-management idle resets as human input.
    /// No event tap, key contents, or input-monitoring permission is needed.
    static func humanActivity() -> (count: UInt64, idle: TimeInterval) {
        PowerSafetyReadings.humanActivity()
    }

    /// Whether someone switched to another user. The login window doesn't count.
    static func anotherUserIsOnConsole() -> Bool {
        var uid: uid_t = 0
        guard let name = SCDynamicStoreCopyConsoleUser(nil, &uid, nil) as String? else { return false }
        return name != "loginwindow" && uid != getuid()
    }

    /// Per-power-source timers from `pmset -g custom`; reading needs no privileges.
    static func sleepTimerSettings() -> SleepTimerSettings? {
        runPMSet(arguments: ["-g", "custom"]).flatMap(SleepTimerSettings.parse(custom:))
    }

    static func normalSleepRestored() -> Bool { PowerSafetyReadings.sleepDisabled() == false }

    /// Includes displays that are asleep. The built-in display doesn't count.
    static func externalDisplayIsOnline() -> Bool? {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success else { return nil }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &displays, &count) == .success else { return nil }
        return displays.prefix(Int(count)).contains { CGDisplayIsBuiltin($0) == 0 }
    }

    /// Not `Process.waitUntilExit()`: on the main thread that spins the run
    /// loop, letting notifications and main-actor work (even a nested tick)
    /// run mid-read, and it never times out.
    private static func runPMSet(arguments: [String]) -> String? {
        switch BoundedCommand.run("/usr/bin/pmset", arguments) {
        case .success(let output):
            return output
        case .failure(let failure):
            logger.error("pmset \(arguments.joined(separator: " "), privacy: .public) \(failure.description, privacy: .public)")
            return nil
        }
    }

    /// While our helper holds SleepDisabled, `pmset -g` can show just that
    /// flag. Only then consult the saved profile for the current source.
    static func activeSettings(ownLeaseActive: Bool = false) -> PowerSettings? {
        guard let before = activePowerSourceKey() else { return nil }
        let timeout = activeSystemSleepTimeoutSeconds(customSource: ownLeaseActive ? before : nil)
        return PowerSettings.validated(timeout: timeout, sourceBefore: before, sourceAfter: activePowerSourceKey())
    }

    /// Zero means the user chose Never. A failed read must suspend enforcement.
    static func activeSystemSleepTimeoutSeconds(customSource: String? = nil) -> TimeInterval? {
        guard let output = runPMSet(arguments: customSource == nil ? ["-g"] : ["-g", "custom"]) else { return nil }
        let timeout = systemSleepTimeoutSeconds(output, customSource: customSource)
        if timeout == nil { logger.error("pmset output did not contain a valid system sleep timer") }
        return timeout
    }

    nonisolated static func systemSleepTimeoutSeconds(_ output: String, customSource: String? = nil) -> TimeInterval? {
        if let customSource {
            guard let source = SleepTimerSource.allCases.first(where: { $0.sectionHeader == customSource + ":" }),
                  let timer = SleepTimerSettings.parse(custom: output)?.timers[source] else { return nil }
            return TimeInterval(timer.systemMinutes) * 60
        }
        for line in output.split(whereSeparator: \.isNewline) {
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 2, parts[0] == "sleep", let minutes = UInt32(parts[1]) else { continue }
            return TimeInterval(minutes) * 60
        }
        return nil
    }

    static func activePowerSourceKey() -> String? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return nil }
        if let providing = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() {
            return providing as String
        }
        return nil
    }

    /// Read charge and power source from one snapshot, independently of pmset.
    static func batteryState() -> BatteryState? {
        PowerSafetyReadings.batteryState()
    }

    /// App-owned assertions retain their existing enforcement behavior. Also
    /// expose standalone system-sleep assertions for explicit closed-lid
    /// permissions; these do not become ordinary enforcement targets.
    static func assertionSnapshot() -> AssertionReadings? {
        var unmanagedDict: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&unmanagedDict) == kIOReturnSuccess,
              let raw = unmanagedDict?.takeRetainedValue() as? [NSNumber: [[String: Any]]]
        else { return nil }

        let onBatteryPower = batteryState()?.isOnBatteryPower == true
        var rows: [(blocker: Blocker, client: pid_t?)] = []
        var reasons: [String] = []
        for (pidNum, assertions) in raw {
            let pid = pid_t(pidNum.int32Value)
            guard pid != getpid() else { continue }
            // Keep meeting signals before filtering to GUI apps: browser
            // helpers and conferencing daemons can own these assertions.
            for assertion in assertions {
                let level = (assertion[assertionLevelKey] as? NSNumber)?.intValue ?? 0
                if level > 0, let name = assertion[assertionNameKey] as? String {
                    reasons.append(MeetingActivity.reason(name,
                        processName: processExecutableURL(pid: pid)?.lastPathComponent))
                }
            }
            let matching = assertions.filter { dict in
                let type = dict[assertionTypeKey] as? String ?? ""
                let level = (dict[assertionLevelKey] as? NSNumber)?.intValue ?? 0
                return (sleepBlockingTypes.contains(type) || type == unenforcedType) && level > 0
            }
            guard !matching.isEmpty else { continue }
            let owner = assertionOwner(pid: pid)
            let executable = processExecutableURL(pid: pid)?.resolvingSymlinksInPath()
            // Background programs can own assertions without belonging to an
            // .app. Give them an exact executable identity, not a name match.
            guard owner != nil || executable != nil else { continue }
            let name = owner?.displayName ?? executable!.lastPathComponent
            if owner == nil && ignoredStandaloneNames.contains(name) { continue }
            if owner == nil && name == audioDaemonName {
                rows += matching.compactMap { audioRow(for: $0, daemonPID: pid) }
                continue
            }
            for a in matching {
                let type = (a[assertionTypeKey] as? String) ?? ""
                let reason = (a[assertionNameKey] as? String) ?? "(unnamed)"
                let identifier: AppIdentifier = owner.map { .bundleID($0.bundleID) } ?? .executablePath(executable!.path)
                let blocker = Blocker(pid: pid, identifier: identifier,
                    displayName: name, reason: reason,
                    alternateIdentifiers: owner?.alternateBundleIDs.map(AppIdentifier.bundleID) ?? [],
                    assertionType: type, participatesInEnforcement: owner?.isBackgroundProgram == false && type != unenforcedType)
                rows.append((blocker, owner == nil ? clientPID(of: a, ownerPID: pid) : nil))
            }
        }
        return AssertionReadings(blockers: markingDuplicates(rows, onBatteryPower: onBatteryPower).sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }, reasons: reasons)
    }

    /// Permission on coreaudiod would cover every app, so its assertions belong
    /// to the process that has audio open.
    private static func audioRow(for assertion: [String: Any], daemonPID: pid_t) -> (blocker: Blocker, client: pid_t?)? {
        guard let client = clientPID(of: assertion, ownerPID: daemonPID), client != getpid() else { return nil }
        let owner = assertionOwner(pid: client)
        let executable = processExecutableURL(pid: client)?.resolvingSymlinksInPath()
        guard let identifier = owner.map({ AppIdentifier.bundleID($0.bundleID) })
                ?? executable.map({ .executablePath($0.path) }),
              let name = owner?.displayName ?? executable?.lastPathComponent,
              owner != nil || !ignoredStandaloneNames.contains(name) else { return nil }
        let type = assertion[assertionTypeKey] as? String ?? ""
        return (Blocker(pid: client, identifier: identifier, displayName: name, reason: "Using audio",
            alternateIdentifiers: owner?.alternateBundleIDs.map(AppIdentifier.bundleID) ?? [],
            assertionType: type, participatesInEnforcement: owner?.isBackgroundProgram == false && type != unenforcedType,
            isAssertedByAudioDaemon: true), client)
    }

    static func assertionOwner(pid: pid_t) -> AssertionOwner? {
        let app = NSRunningApplication(processIdentifier: pid)
        let runningIdentity = app?.bundleIdentifier.map {
            AssertionOwner(bundleID: $0, displayName: app?.localizedName ?? $0)
        }
        let executableURL = app?.executableURL ?? processExecutableURL(pid: pid)
        return AssertionOwnerResolver.resolve(runningApp: runningIdentity,
                                              executableURL: executableURL?.resolvingSymlinksInPath(),
                                              hasDockIcon: app?.activationPolicy == .regular,
                                              host: { responsiblePID(for: pid).flatMap { assertionOwner(pid: $0) } }) { url in
            guard let bundle = Bundle(url: url), let id = bundle.bundleIdentifier, !id.isEmpty else { return nil }
            let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
                ?? bundle.object(forInfoDictionaryKey: "CFBundleName") as? String
                ?? url.deletingPathExtension().lastPathComponent
            return AssertionOwner(bundleID: id, displayName: name)
        }
    }

    /// The process macOS holds responsible for a service, as Activity Monitor
    /// and privacy prompts show it. No public API reports this.
    private static let responsiblePIDFunction: (@convention(c) (pid_t) -> pid_t)? = {
        let defaultHandle = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        return dlsym(defaultHandle, "responsibility_get_pid_responsible_for_pid")
            .map { unsafeBitCast($0, to: (@convention(c) (pid_t) -> pid_t).self) }
    }()

    private static func responsiblePID(for pid: pid_t) -> pid_t? {
        guard let responsible = responsiblePIDFunction?(pid), responsible > 0, responsible != pid,
              // Follow only one step, so a cycle can't recurse.
              responsiblePIDFunction?(responsible) == responsible else { return nil }
        return responsible
    }

    private static func processExecutableURL(pid: pid_t) -> URL? {
        // PROC_PIDPATHINFO_MAXSIZE is (4 * MAXPATHLEN), a macro Swift does not import.
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = buffer.withUnsafeMutableBytes {
            proc_pidpath(pid, $0.baseAddress, UInt32($0.count))
        }
        guard length > 0 else { return nil }
        return URL(filePath: String(cString: buffer))
    }
}
