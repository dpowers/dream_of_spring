import Foundation
import Observation
import os
import Darwin

@MainActor
@Observable
final class SleepEnforcer {
    private static let logger = Logger(subsystem: "art.gardenplanner.dream-of-spring", category: "enforcer")

    private(set) var idleSeconds: TimeInterval = 0
    private(set) var configuredTimeoutSeconds: TimeInterval = 0
    private(set) var hasValidSettings = false
    private(set) var powerSource: String = ""
    private(set) var battery: BatteryState?
    private var batteryProtection = BatteryProtection()
    var batteryPlan: BatteryPlan? { batteryProtection.plan }
    var batteryIdleLimitSeconds: TimeInterval? { batteryPlan?.idleLimitSeconds }
    var batteryDrainPerHour: Double? { batteryProtection.drainPerHour }
    let batteryPreferences: BatteryPreferences
    let closedLidPreferences: ClosedLidPreferences
    let closedLidController: ClosedLidController
    let sleepTimers: SleepTimerController
    private(set) var lidState: LidState = .unavailable
    private(set) var closedLidLeaseSeconds: TimeInterval = 0
    private(set) var closedLidSuspended = false
    private var keepAwakeDeadline: TimeInterval?
    var keepAwakeRemaining: TimeInterval? {
        keepAwakeDeadline.map { max(0, $0 - uptime()) }
    }
    private var suspendedInputCount: UInt64?
    private var sleepRequestPending = false
    /// Whether the automatic request being released for is still wanted.
    /// Partial samples never evaluate normal enforcement, so their
    /// `.doNothing` must not cancel a request a full sample made.
    private var automaticSleepWanted = false
    private var isTerminating = false
    private(set) var blockers: [Blocker] = []
    var assertionsAvailable: Bool { latestInputs?.assertionsAvailable == true }
    var idleTimeAvailable: Bool { latestInputs?.idleSeconds != nil }
    /// True when any process is capturing from the camera / microphone —
    /// a live call or recording. Battery reserve protection can override this.
    private(set) var cameraActivity: ActivityState = .unknown
    private(set) var microphoneActivity: ActivityState = .unknown
    private(set) var isCaptureProtected = true
    var cameraInUse: Bool { cameraActivity == .active }
    var microphoneInUse: Bool { microphoneActivity == .active }
    private var captureClearance = ActivityClearance()
    private var meetingClearance = ActivityClearance()
    var captureQuietSecondsRemaining: TimeInterval { captureClearance.remainingSeconds }
    var meetingQuietSecondsRemaining: TimeInterval { meetingClearance.remainingSeconds }
    private(set) var lastCaptureResetReason = "App startup"
    private(set) var lastCaptureResetAt: Date?
    private(set) var lastSampleAt: Date?
    private(set) var meetingActivity: ActivityState = .unknown
    private(set) var isMeetingProtected = true
    private let uptime: @MainActor () -> TimeInterval
    private let wallClock: @MainActor () -> Date
    private(set) var lastDecision: EnforcerAction = .doNothing
    private(set) var lastSleepAttemptAt: Date?
    private var lastSleepAttemptUptime: TimeInterval?
    // A failed Sleep Now must stay visible even if there are no blockers.
    // A failed release means we never sent the sleep request to macOS.
    private(set) var sleepFailure: String?
    private var failedManualSleep = false
    private(set) var isPaused: Bool = false
    private(set) var pausedUntil: Date?

    let whitelist: Whitelist
    private let readInputs: @MainActor () -> EnforcerReadings
    private let requestSleep: @MainActor () -> Bool

    private let startAutomatically: Bool
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var powerSourceObserver: PowerSourceObserver?
    @ObservationIgnored private var warningController: BatteryWarningController?
    private var latestInputs: EnforcerReadings?
    private var lastFullSampleUptime: TimeInterval = 0
    private var isSleeping = false

    init(
        whitelist: Whitelist? = nil,
        batteryPreferences: BatteryPreferences? = nil,
        closedLidPreferences: ClosedLidPreferences? = nil,
        closedLidController: ClosedLidController? = nil,
        sleepTimers: SleepTimerController? = nil,
        startAutomatically: Bool = true,
        uptime: @MainActor @escaping () -> TimeInterval = { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000 },
        wallClock: @MainActor @escaping () -> Date = { Date() },
        readInputs: @MainActor @escaping () -> EnforcerReadings = { EnforcerReadings.read() },
        requestSleep: @MainActor @escaping () -> Bool = {
            print("[Dream Of Spring] would call IOPMSleepSystem now")
            return true
        }
    ) {
        self.whitelist = whitelist ?? Whitelist()
        self.batteryPreferences = batteryPreferences ?? BatteryPreferences()
        self.closedLidPreferences = closedLidPreferences ?? ClosedLidPreferences()
        self.closedLidController = closedLidController ?? ClosedLidController(disabled: !startAutomatically || EnforcementRuntime.isDisabled)
        self.sleepTimers = sleepTimers ?? SleepTimerController(disabled: !startAutomatically || EnforcementRuntime.isDisabled)
        self.requestSleep = requestSleep
        self.readInputs = readInputs
        self.uptime = uptime
        self.wallClock = wallClock
        self.startAutomatically = startAutomatically
        guard startAutomatically else { return }
        self.closedLidController.prepareSupport()
        warningController = BatteryWarningController()
        powerSourceObserver = PowerSourceObserver(onChange: { [weak self] in self?.tick() },
            onSleep: { [weak self] in self?.prepareForSleep() },
            onWake: { [weak self] in self?.didWake() })
        tick()
    }

    /// Blockers whose whitelist policy doesn't (yet) exempt them given the
    /// current idle time. Drives both the decision logic and the menu's
    /// "Status" line.
    var activeBlockers: [Blocker] {
        blockers.filter { isActive(blocker: $0) }
    }

    /// Blockers without an `.alwaysAllow` entry — including any `.allowUpTo`
    /// blockers whose grace window hasn't elapsed yet. Used by the status
    /// icon, where "active right now" is too narrow.
    var nonAlwaysAllowedBlockers: [Blocker] {
        blockers.filter { blocker in
            !blocker.policyIdentifiers.contains { whitelist.policy(for: $0) == .alwaysAllow }
        }
    }

    func status(for blocker: Blocker) -> BlockerStatus {
        BlockerStatus.evaluate(
            participatesInEnforcement: blocker.participatesInEnforcement,
            hasPolicy: whitelist.policy(for: blocker.policyIdentifiers) != nil,
            deadline: whitelist.sleepDeadline(for: blocker.policyIdentifiers, configuredTimeout: configuredTimeoutSeconds),
            idleSeconds: idleSeconds,
            closedLidProtected: closedLidLeaseSeconds > 0 && eligibleClosedLidBlockers.contains(blocker),
            batteryRemainingSeconds: batteryPlan?.remainingSeconds)
    }

    var sleepDeadlineSeconds: TimeInterval? {
        whitelist.sleepDeadline(for: blockers.filter(\.participatesInEnforcement).flatMap(\.policyIdentifiers), configuredTimeout: configuredTimeoutSeconds)
    }

    var eligibleClosedLidBlockers: [Blocker] {
        blockers.filter { blocker in
            guard blocker.requestsSystemSleepPrevention,
                  let permission = closedLidPreferences.permission(for: blocker.policyIdentifiers),
                  let battery else { return false }
            return !permission.onlyOnExternalPower || !battery.isOnBatteryPower
        }
    }

    /// Reserve the menu bar warning for an actual request that the helper can't honor.
    var closedLidNeedsAttention: Bool {
        closedLidLeaseSeconds > 0 && (!closedLidController.canUseHelper || closedLidController.hasFailure)
    }

    /// nil while idle: waiting for an allowed assertion is the normal state, not worth a menu line.
    var closedLidStatus: String? {
        if lidState == .unavailable { return "Keep Awake can’t detect the lid position." }
        if closedLidSuspended { return "Closed-lid protection suspended until your next input" }
        if battery == nil { return "Keep Awake needs a battery reading." }
        // Active protection is shown on the "Keeping Mac awake" rows instead.
        if closedLidController.isActive { return nil }
        if closedLidLeaseSeconds > 0 {
            return "Waiting for confirmation. Keep the lid open."
        }
        return nil
    }

    var effectiveSleepRemainingSeconds: TimeInterval? {
        let batteryRemaining = batteryPlan?.remainingSeconds
        guard closedLidLeaseSeconds == 0, !isPaused, hasValidSettings, configuredTimeoutSeconds > 0,
              !isCaptureProtected, !isMeetingProtected,
              let normal = sleepDeadlineSeconds, normal.isFinite else { return batteryRemaining }
        return min(batteryRemaining ?? .infinity, max(0, normal - idleSeconds))
    }

    var batteryWarningPlan: BatteryPlan? {
        guard let plan = batteryPlan,
              effectiveSleepRemainingSeconds == plan.remainingSeconds else { return nil }
        // Don't promise a battery countdown when the ordinary sleep deadline
        // will act sooner. Those earlier settings still take precedence.
        return plan
    }

    private func isActive(blocker: Blocker) -> Bool {
        if batteryPlan?.remainingSeconds == 0 { return true }
        guard blocker.participatesInEnforcement else { return false }
        guard let deadline = whitelist.sleepDeadline(
            for: blocker.policyIdentifiers, configuredTimeout: configuredTimeoutSeconds
        ) else { return false }
        return idleSeconds >= deadline
    }

    func pause(for duration: TimeInterval?) {
        isPaused = true
        pausedUntil = duration.map { wallClock().addingTimeInterval($0) }
        if let duration {
            Self.logger.info("Paused for \(Int(duration), privacy: .public) seconds")
        } else {
            Self.logger.info("Paused indefinitely")
        }
    }

    func resume() {
        isPaused = false
        pausedUntil = nil
        Self.logger.info("Resumed")
    }

    func tick() {
        guard !isSleeping, !isTerminating else { return }
        let inputs = readInputs()
        lastFullSampleUptime = uptime()
        evaluate(inputs, fullSample: true)
    }

    func batterySettingsChanged() { tick() }

    func closedLidSettingsChanged() {
        tick()
    }

    /// Re-read pmset now rather than waiting up to 30 s to enforce the new timer.
    func setSleepTimer(minutes: Int, for source: SleepTimerSource) {
        sleepTimers.set(minutes: minutes, for: source) { [weak self] in self?.tick() }
    }

    /// One session, measured from the latest selection. Never persist an override.
    func keepAwake(minutes: Int) {
        guard (1...SleepTimerSettings.maximumMinutes).contains(minutes),
              !isSleeping, !isTerminating, !sleepRequestPending else { return }
        closedLidSuspended = false
        keepAwakeDeadline = uptime() + TimeInterval(minutes * 60)
        tick()
    }

    func cancelKeepAwake() {
        keepAwakeDeadline = nil
        tick()
    }

    func sleepNow() {
        suspendClosedLidProtection()
        performSleepRequest(manual: true)
    }

    func prepareForTermination(_ completion: @escaping @MainActor () -> Void) {
        isTerminating = true
        keepAwakeDeadline = nil
        pollTask?.cancel()
        closedLidController.releaseForSleep { success, _ in
            if success { completion() }
            else {
                // Even if the helper cannot reply, its independent lease expires.
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(ClosedLidService.maximumLeaseSeconds + 1))
                    completion()
                }
            }
        }
    }

    private func suspendClosedLidProtection() {
        keepAwakeDeadline = nil
        closedLidSuspended = true
        suspendedInputCount = startAutomatically ? PowerSafetyReadings.humanActivity().count : latestInputs?.humanInputCount
        closedLidLeaseSeconds = 0
        closedLidController.update(seconds: 0, protectBattery: batteryPreferences.isEnabled,
            reserve: batteryPreferences.reservePercentage)
    }

    private func performSleepRequest(manual: Bool = false) {
        guard !sleepRequestPending else { return }
        sleepRequestPending = true
        let inputCount = startAutomatically ? PowerSafetyReadings.humanActivity().count : latestInputs?.humanInputCount
        closedLidController.releaseForSleep { [weak self] success, _ in
            guard let self else { return }
            self.sleepRequestPending = false
            guard !self.isTerminating else { return }
            guard success else {
                self.failedManualSleep = manual
                self.sleepFailure = "Couldn’t finish turning off Keep Awake. Sleep wasn’t requested."
                return
            }
            let currentInput = self.startAutomatically ? PowerSafetyReadings.humanActivity().count : self.latestInputs?.humanInputCount
            // The helper round trip is asynchronous. Input or a changed policy
            // during it may have cancelled an automatic sleep deadline.
            if !manual && (currentInput != inputCount || !self.automaticSleepWanted) { return }
            let accepted = self.requestSleep()
            self.failedManualSleep = manual && !accepted
            self.sleepFailure = accepted ? nil : (manual
                ? "Sleep Now failed. Try again or copy sleep diagnostics."
                : "Automatic sleep failed. Dream Of Spring will retry if still needed.")
            self.lastSleepAttemptAt = self.wallClock()
            self.lastSleepAttemptUptime = self.uptime()
        }
    }

    func prepareForSleep() {
        sleepFailure = nil
        suspendClosedLidProtection()
        isSleeping = true
        pollTask?.cancel()
        warningController?.hide()
        batteryProtection.resetDrainEstimate()
    }

    func didWake() {
        isSleeping = false
        // Preserve the interaction timestamp and deadline across every wake;
        // only a short floor lets a person reach the keyboard first.
        batteryProtection.resetDrainEstimate()
        batteryProtection.noteWake(now: uptime())
        tick()
    }

    private func evaluate(_ inputs: EnforcerReadings, fullSample: Bool) {
        // Auto-resume if a timed pause has elapsed.
        if isPaused, let until = pausedUntil, wallClock() >= until {
            resume()
        }

        latestInputs = inputs
        // Missing idle time must never advance the ordinary sleep deadline.
        idleSeconds = inputs.idleSeconds ?? 0
        hasValidSettings = inputs.settings != nil
        configuredTimeoutSeconds = inputs.settings?.timeoutSeconds ?? 0
        powerSource = inputs.settings?.source ?? ""
        battery = inputs.battery
        batteryProtection.update(battery: battery, idle: inputs.humanIdleSeconds ?? idleSeconds,
                                 inputCount: inputs.humanInputCount, now: uptime(),
                                 enabled: batteryPreferences.isEnabled, reserve: batteryPreferences.reservePercentage)
        blockers = inputs.blockers
        lidState = inputs.lidState
        if closedLidSuspended, let previous = suspendedInputCount,
           let current = inputs.humanInputCount, previous != current {
            closedLidSuspended = false
        }
        let remaining = keepAwakeRemaining ?? 0
        if remaining == 0 || batteryPlan?.remainingSeconds == 0 { keepAwakeDeadline = nil }
        let eligible = inputs.assertionsAvailable ? eligibleClosedLidBlockers : []
        closedLidLeaseSeconds = ClosedLidPolicy.leaseSeconds(lid: lidState, battery: battery,
            remainingBatterySeconds: batteryPlan?.remainingSeconds,
            suspended: closedLidSuspended || sleepRequestPending || isTerminating,
            hasEligibleAssertion: !eligible.isEmpty, timerRemaining: remaining)
        closedLidController.update(seconds: closedLidLeaseSeconds,
            allowOnBattery: keepAwakeDeadline != nil || eligible.contains {
                closedLidPreferences.permission(for: $0.policyIdentifiers)?.onlyOnExternalPower == false
            },
            protectBattery: batteryPreferences.isEnabled, reserve: batteryPreferences.reservePercentage)
        cameraActivity = inputs.cameraActivity
        microphoneActivity = inputs.microphoneActivity
        lastSampleAt = wallClock()
        let captureState = ActivityState.combined([cameraActivity, microphoneActivity])
        if fullSample && captureState != .inactive {
            var reasons: [String] = []
            if cameraActivity != .inactive {
                reasons.append(cameraActivity == .active ? "Camera was in use" : "Camera status read failed")
            }
            if microphoneActivity != .inactive {
                reasons.append(microphoneActivity == .active ? "Microphone was in use" : "Microphone status read failed")
            }
            lastCaptureResetReason = reasons.joined(separator: " · ")
            lastCaptureResetAt = lastSampleAt
            Self.logger.notice("Capture quiet window reset: \(self.lastCaptureResetReason, privacy: .public)")
        }
        let sampleUptime = uptime()
        meetingActivity = inputs.meetingActivity
        isMeetingProtected = !meetingClearance.permitsSleep(state: meetingActivity, uptime: sampleUptime)
        isCaptureProtected = !captureClearance.permitsSleep(
            state: captureState, uptime: sampleUptime)

        let active = activeBlockers
        let snapshot = EnforcerSnapshot(
            idleSeconds: idleSeconds,
            configuredTimeoutSeconds: configuredTimeoutSeconds,
            hasActiveBlocker: fullSample && blockers.contains(where: \.participatesInEnforcement),
            isCaptureActive: isCaptureProtected,
            secondsSinceLastSleepAttempt: secondsSinceLastSleepAttempt,
            isPaused: isPaused,
            enforcementDeadlineSeconds: sleepDeadlineSeconds,
            isMeetingProtected: isMeetingProtected,
            batteryIdleSeconds: batteryPlan?.idleSeconds ?? 0,
            batteryIdleLimitSeconds: batteryIdleLimitSeconds,
            isClosedLidProtected: closedLidLeaseSeconds > 0
        )
        lastDecision = Decider.decide(snapshot)
        if lastDecision == .requestSleep { automaticSleepWanted = true }
        else if fullSample { automaticSleepWanted = false }
        if lastDecision == .requestSleep {
            Self.logger.info("Forcing sleep — idle=\(Int(self.idleSeconds), privacy: .public)s timeout=\(Int(self.configuredTimeoutSeconds), privacy: .public)s active-blockers=\(active.count, privacy: .public)")
            performSleepRequest()
        } else if !failedManualSleep && active.isEmpty && batteryPlan?.remainingSeconds != 0 {
            // Nothing is keeping the Mac awake any more (user returned, or the
            // blocker released its assertion), so a prior failure is stale —
            // clear it rather than showing the warning until the next attempt.
            sleepFailure = nil
        }
        warningController?.update(plan: batteryWarningPlan, battery: battery, reserve: batteryPreferences.reservePercentage)
        scheduleNextPoll()
    }

    /// Shorten the final poll to the battery deadline; don't add the normal
    /// 15-second grace or a full polling interval to either battery cap.
    var nextPollSeconds: TimeInterval {
        var base = closedLidPreferences.permissions.isEmpty ? 30.0 : ClosedLidService.pollSeconds
        if let remaining = keepAwakeRemaining {
            base = min(ClosedLidService.pollSeconds, remaining)
        }
        guard let plan = batteryPlan else { return base }
        let remaining = plan.remainingSeconds
        if remaining > 60 { return min(base, remaining - 60) }
        if remaining > 0 { return min(1, remaining) }
        let cooldown = Decider.cooldownSeconds - secondsSinceLastSleepAttempt
        return cooldown > 0 ? min(base, cooldown) : base
    }

    private func scheduleNextPoll() {
        guard startAutomatically, !isSleeping, !isTerminating else { return }
        pollTask?.cancel()
        let delay = nextPollSeconds
        pollTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self else { return }
            if self.uptime() - self.lastFullSampleUptime >= 30 || self.latestInputs == nil || self.keepAwakeRemaining == 0 {
                self.tick()
            } else if let inputs = self.latestInputs {
                self.evaluate(inputs.refreshingBatteryAndInput(refreshAssertions: !self.closedLidPreferences.permissions.isEmpty), fullSample: false)
            }
        }
    }

    private var secondsSinceLastSleepAttempt: TimeInterval {
        guard let last = lastSleepAttemptUptime else { return .greatestFiniteMagnitude }
        return uptime() - last
    }

    /// Uses cached samples so copying diagnostics cannot trigger enforcement.
    var diagnostics: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        let deadline = sleepDeadlineSeconds.map { String($0) } ?? "none"
        let blockerLines = blockers.map { "\($0.displayName) (PID \($0.pid)): \($0.reason)" }.joined(separator: "\n")
        return """
        Dream Of Spring \(version)
        macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)
        Last sample: \(lastSampleAt?.ISO8601Format() ?? "none")
        Paused: \(isPaused)
        Power settings valid: \(hasValidSettings); source: \(powerSource)
        Battery: \(battery.map { String($0.percentage) + "%; on battery: " + String($0.isOnBatteryPower) } ?? "unavailable"); idle cap: \(batteryIdleLimitSeconds.map { String($0) + "s" } ?? "none")
        Reserve protection: \(batteryPreferences.isEnabled); target: \(batteryPreferences.reservePercentage)%
        Drain: \(batteryDrainPerHour.map { String($0) + " percentage points/hour" } ?? "estimating"); reason: \(batteryPlan?.reason.rawValue ?? "none")
        Human idle: \(batteryPlan?.idleSeconds ?? 0)s; battery time remaining: \(batteryPlan?.remainingSeconds ?? 0)s
        Idle: \(idleTimeAvailable ? "\(idleSeconds)s" : "unavailable"); configured timeout: \(configuredTimeoutSeconds)s; enforcement deadline: \(deadline)s
        Camera: \(cameraActivity.rawValue); microphone: \(microphoneActivity.rawValue)
        Capture protected: \(isCaptureProtected); quiet time remaining: \(captureQuietSecondsRemaining)s
        Last capture wait reset: \(lastCaptureResetReason) at \(lastCaptureResetAt?.ISO8601Format() ?? "startup")
        Meeting: \(meetingActivity.rawValue); protected: \(isMeetingProtected); quiet time remaining: \(meetingQuietSecondsRemaining)s
        Lid: \(lidState.rawValue); permission count: \(closedLidPreferences.permissions.count); lease: \(closedLidLeaseSeconds)s
        Keep-awake timer: \(keepAwakeRemaining.map { String($0) + "s" } ?? "off")
        Closed-lid protection active: \(closedLidController.isActive); helper: \(closedLidController.message)
        Last timer change error: \(sleepTimers.failure ?? "none")
        Decision: \(lastDecision)
        Last request sent to macOS: \(lastSleepAttemptAt?.ISO8601Format() ?? "none")
        Sleep error: \(sleepFailure ?? "none")
        Blockers:
        \(assertionsAvailable ? (blockerLines.isEmpty ? "none" : blockerLines) : "unavailable")
        """
    }
}
