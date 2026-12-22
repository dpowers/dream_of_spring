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
    private(set) var isTooHotForKeepAwake = false
    private(set) var isSleepDisabledElsewhere = false
    private var lidMonitor = ClosedLidSleepMonitor()
    private var lastExternalPowerAt: TimeInterval?
    private var hasExternalPower = false
    private var lastCallAt: TimeInterval?
    private var idleTimerNeedsRestart = false
    private var keepAwakeDeadline: TimeInterval?
    var keepAwakeRemaining: TimeInterval? {
        keepAwakeDeadline.map { max(0, $0 - uptime()) }
    }
    private var suspendedInputCount: UInt64?
    private var pendingSleepID: UUID?
    private var sleepRequestPending: Bool { pendingSleepID != nil }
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
    private(set) var lastCaptureReadFailed = false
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
    private(set) var sleepFailure: String? {
        didSet { if let sleepFailure { lastSleepFailure = "\(sleepFailure) (\(wallClock().ISO8601Format()))" } }
    }
    /// Kept for diagnostics: opening the menu takes user input, which ends the
    /// need for sleep and so clears `sleepFailure`.
    private var lastSleepFailure: String?
    private var failedManualSleep = false
    private(set) var isPaused: Bool = false
    private var pauseDeadline: TimeInterval?
    var pausedUntil: Date? { pauseDeadline.map { wallClock().addingTimeInterval($0 - uptime()) } }

    let whitelist: Whitelist
    private let readInputs: @MainActor () -> EnforcerReadings
    private let requestSleep: @MainActor () -> Bool
    private let restartIdleTimer: @MainActor () -> Void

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
        readInputs: (@MainActor () -> EnforcerReadings)? = nil,
        requestSleep: @MainActor @escaping () -> Bool = {
            print("[Dream Of Spring] would call IOPMSleepSystem now")
            return true
        },
        restartIdleTimer: @MainActor @escaping () -> Void = {}
    ) {
        self.whitelist = whitelist ?? Whitelist()
        self.batteryPreferences = batteryPreferences ?? BatteryPreferences()
        self.closedLidPreferences = closedLidPreferences ?? ClosedLidPreferences()
        self.closedLidController = closedLidController ?? ClosedLidController(disabled: !startAutomatically || EnforcementRuntime.isDisabled)
        self.sleepTimers = sleepTimers ?? SleepTimerController(disabled: !startAutomatically || EnforcementRuntime.isDisabled)
        self.requestSleep = requestSleep
        self.restartIdleTimer = restartIdleTimer
        self.readInputs = readInputs ?? { [controller = self.closedLidController] in
            EnforcerReadings.read(ownLeaseActive: controller.hasOutstandingLease)
        }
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
            isEnforced(blocker) &&
                !blocker.policyIdentifiers.contains { whitelist.policy(for: $0) == .alwaysAllow }
        }
    }

    func status(for blocker: Blocker) -> BlockerStatus {
        var deadline = whitelist.sleepDeadline(for: blocker.policyIdentifiers, configuredTimeout: configuredTimeoutSeconds)
        if !blocker.participatesInEnforcement, let own = deadline, let shared = sleepDeadlineSeconds {
            // A standalone program's limit doesn't postpone other apps' forced sleep.
            deadline = min(own, shared)
        }
        return BlockerStatus.evaluate(
            participatesInEnforcement: isEnforced(blocker),
            hasPolicy: whitelist.policy(for: blocker.policyIdentifiers) != nil,
            deadline: deadline,
            idleSeconds: idleSeconds,
            closedLidProtected: closedLidLeaseSeconds > 0 && eligibleClosedLidBlockers.contains(blocker),
            closedLidRemainingSeconds: [timeLimitRemaining(for: blocker), powerLossGraceRemaining(for: blocker)]
                .compactMap(\.self).min(),
            batteryRemainingSeconds: batteryPlan?.remainingSeconds,
            forcedSleepRemainingSeconds: sleepDeadlineSeconds.flatMap { $0.isFinite ? max(0, $0 - idleSeconds) : nil })
    }

    /// "Allow up to…" limits closed-lid protection too. `nil` means no limit.
    /// Without an idle time a limit can't be kept, so it counts as reached.
    private func timeLimitRemaining(for blocker: Blocker) -> TimeInterval? {
        guard case .allowUpTo = whitelist.policy(for: blocker.policyIdentifiers),
              let deadline = whitelist.sleepDeadline(for: blocker.policyIdentifiers, configuredTimeout: configuredTimeoutSeconds)
        else { return nil }
        return idleTimeAvailable ? max(0, deadline - idleSeconds) : 0
    }

    /// Standalone programs lead to forced sleep only with a time limit, which
    /// the menu offers together with their closed-lid permission.
    private func isEnforced(_ blocker: Blocker) -> Bool {
        if blocker.participatesInEnforcement { return true }
        guard case .executablePath = blocker.identifier, blocker.requestsSystemSleepPrevention,
              closedLidPreferences.permission(for: blocker.policyIdentifiers) != nil,
              case .allowUpTo = whitelist.policy(for: blocker.policyIdentifiers) else { return false }
        return true
    }

    /// Time left for an app whose protection needs the power that was just lost.
    private func powerLossGraceRemaining(for blocker: Blocker) -> TimeInterval? {
        guard battery?.isOnBatteryPower == true, let lastExternalPowerAt,
              closedLidPreferences.permission(for: blocker.policyIdentifiers)?.onlyOnExternalPower == true else { return nil }
        return max(0, lastExternalPowerAt + ClosedLidService.powerLossGraceSeconds - uptime())
    }

    /// Only enforced requests lead to forced sleep, but sleep affects every app
    /// that is asking, so all their policies count. A standalone program's time
    /// limit counts only without such an app: it can end that program's request
    /// but never postpones sleep.
    var sleepDeadlineSeconds: TimeInterval? {
        let enforced = blockers.filter(isEnforced)
        guard !enforced.isEmpty else { return nil }
        if isMacOSUpdating { return .infinity }
        var identifiers = blockers.flatMap(\.policyIdentifiers).filter { if case .bundleID = $0 { true } else { false } }
        if !enforced.contains(where: \.participatesInEnforcement) { identifiers += enforced.flatMap(\.policyIdentifiers) }
        return whitelist.sleepDeadline(for: identifiers, configuredTimeout: configuredTimeoutSeconds)
    }

    var isMacOSUpdating: Bool { blockers.contains(where: \.isForMacOSUpdate) }

    /// Leaves out rows that repeat another one, unless their own permission is
    /// what protects the Mac.
    var listedBlockers: [Blocker] {
        let eligible = Set(eligibleClosedLidBlockers)
        return blockers.filter { !$0.duplicatesClient || eligible.contains($0) }
    }

    var eligibleClosedLidBlockers: [Blocker] {
        blockers.filter { blocker in
            guard blocker.requestsSystemSleepPrevention,
                  let permission = closedLidPreferences.permission(for: blocker.policyIdentifiers),
                  timeLimitRemaining(for: blocker) != 0,
                  let battery else { return false }
            return !permission.onlyOnExternalPower || !battery.isOnBatteryPower || hasExternalPower
        }
    }

    /// Reserve the menu bar warning for an actual request that the helper can't honor.
    var closedLidNeedsAttention: Bool {
        closedLidLeaseSeconds > 0 && (!closedLidController.canUseHelper || closedLidController.hasFailure)
    }

    /// True while something other than an app's own policy stops forced sleep,
    /// so no per-app deadline applies. The quiet wait after a call has its own
    /// countdown and doesn't count.
    var isForcedSleepOnHold: Bool {
        if isSleepDisabledElsewhere { return true }
        guard batteryPlan?.remainingSeconds != 0 else { return false }
        return isPaused || !hasValidSettings || configuredTimeoutSeconds == 0 || !idleTimeAvailable
            || closedLidLeaseSeconds > 0 || isMacOSUpdating
            || [cameraActivity, microphoneActivity, meetingActivity].contains { $0 != .inactive }
    }

    var effectiveSleepRemainingSeconds: TimeInterval? {
        let batteryRemaining = batteryPlan?.remainingSeconds
        guard closedLidLeaseSeconds == 0, !isPaused, hasValidSettings, configuredTimeoutSeconds > 0,
              !isCaptureProtected, !isMeetingProtected,
              let normal = sleepDeadlineSeconds, normal.isFinite else { return batteryRemaining }
        return min(batteryRemaining ?? .infinity, max(0, normal - idleSeconds))
    }

    var batteryWarningPlan: BatteryPlan? {
        // macOS refuses sleep while something else has turned it off.
        guard let plan = batteryPlan, !isSleepDisabledElsewhere,
              effectiveSleepRemainingSeconds == plan.remainingSeconds else { return nil }
        // Don't promise a battery countdown when the ordinary sleep deadline
        // will act sooner. Those earlier settings still take precedence.
        return plan
    }

    private func isActive(blocker: Blocker) -> Bool {
        if batteryPlan?.remainingSeconds == 0 { return true }
        guard isEnforced(blocker) else { return false }
        guard let deadline = whitelist.sleepDeadline(
            for: blocker.policyIdentifiers, configuredTimeout: configuredTimeoutSeconds
        ) else { return false }
        return idleSeconds >= deadline
    }

    func pause(for duration: TimeInterval?) {
        isPaused = true
        pauseDeadline = duration.map { uptime() + $0 }
        if let duration {
            Self.logger.info("Paused for \(Int(duration), privacy: .public) seconds")
        } else {
            Self.logger.info("Paused indefinitely")
        }
    }

    func resume() {
        isPaused = false
        pauseDeadline = nil
        Self.logger.info("Resumed")
    }

    func tick() {
        sampleForEnforcement()
    }

    private func sampleForEnforcement(previousInputCount: UInt64? = nil) {
        guard !isSleeping, !isTerminating else { return }
        let inputs = readInputs()
        lastFullSampleUptime = uptime()
        // HIDIdleTime and the Quartz counter can update at different times.
        // New input during restoration cancels this attempt even if the
        // registry still reports the old idle duration.
        let interacted = previousInputCount != nil && previousInputCount != inputs.humanInputCount
        evaluate(inputs, fullSample: true, interactedDuringRelease: interacted)
    }

    /// Full samples can be thirty seconds apart. Don't open the menu on a list
    /// of apps and idle times that old.
    func refreshForMenu() {
        if uptime() - lastFullSampleUptime >= 2 { tick() }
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
              !isSleeping, !isTerminating else { return }
        closedLidSuspended = false
        keepAwakeDeadline = uptime() + TimeInterval(minutes * 60)
        tick()
    }

    func cancelKeepAwake() {
        keepAwakeDeadline = nil
        tick()
    }

    func repairKeepAwake() async {
        guard !isSleeping, !isTerminating, !sleepRequestPending, !sleepTimers.isChanging,
              closedLidController.canRepair else { return }
        await closedLidController.repairRegistration()
        guard !isTerminating else { return }
        if closedLidController.needsApproval { closedLidController.openApprovalSettings() }
        // Recompute eligibility and time left, including cancellation during repair.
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
        guard !sleepRequestPending, !isSleeping, !isTerminating else { return }
        let id = UUID()
        pendingSleepID = id
        let inputCount = latestInputs?.humanInputCount
        var needsFreshSample = false
        closedLidController.releaseForSleep { [weak self] success, _ in
            guard let self, self.pendingSleepID == id else { return }
            self.pendingSleepID = nil
            guard !self.isSleeping, !self.isTerminating else { return }
            guard success else {
                self.failedManualSleep = manual
                self.sleepFailure = "Couldn’t finish turning off Keep Awake. Sleep wasn’t requested."
                return
            }
            // A helper round trip can outlast a change of power source, a
            // pause, or a new call. Recompute from fresh sensors once restored.
            // With no override left, releaseForSleep completes synchronously.
            if !manual && needsFreshSample {
                self.sampleForEnforcement(previousInputCount: inputCount)
                return
            }
            if !manual && self.startAutomatically && PowerInfo.humanActivity().count != inputCount { return }
            let accepted = self.requestSleep()
            self.failedManualSleep = manual && !accepted
            self.sleepFailure = accepted ? nil : (manual
                ? "Sleep Now failed. Try again or copy sleep diagnostics."
                : "Automatic sleep failed. Dream Of Spring will retry if still needed.")
            self.lastSleepAttemptAt = self.wallClock()
            self.lastSleepAttemptUptime = self.uptime()
        }
        needsFreshSample = true
    }

    func prepareForSleep() {
        pendingSleepID = nil
        sleepFailure = nil
        suspendClosedLidProtection()
        idleTimerNeedsRestart = false
        // Whatever happens to the lid from here is up to macOS.
        lidMonitor = ClosedLidSleepMonitor()
        isSleeping = true
        pollTask?.cancel()
        warningController?.hide()
        batteryProtection.resetDrainEstimate()
    }

    func didWake() {
        isSleeping = false
        lidMonitor = ClosedLidSleepMonitor()
        // Time asleep is not confirmed camera, microphone or meeting inactivity.
        captureClearance = ActivityClearance()
        meetingClearance = ActivityClearance()
        lastCaptureResetReason = "System wake"
        lastCaptureReadFailed = false
        lastCaptureResetAt = wallClock()
        // Preserve the interaction timestamp and deadline across every wake;
        // only a short floor lets a person reach the keyboard first.
        batteryProtection.resetDrainEstimate()
        batteryProtection.noteWake(now: uptime())
        tick()
    }

    private func evaluate(_ inputs: EnforcerReadings, fullSample: Bool, interactedDuringRelease: Bool = false) {
        // Auto-resume if a timed pause has elapsed.
        if let deadline = pauseDeadline, uptime() >= deadline {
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
        if battery?.isOnBatteryPower == false { lastExternalPowerAt = uptime() }
        // Protection already wanted gets a short grace period; see
        // `powerLossGraceSeconds`. The helper refuses to start it on battery.
        hasExternalPower = closedLidLeaseSeconds > 0
            && lastExternalPowerAt.map { uptime() - $0 < ClosedLidService.powerLossGraceSeconds } ?? false
        blockers = inputs.blockers
        lidState = inputs.lidState
        isTooHotForKeepAwake = inputs.isTooHotForKeepAwake
        isSleepDisabledElsewhere = inputs.isSleepDisabledElsewhere
        if closedLidSuspended, let previous = suspendedInputCount,
           let current = inputs.humanInputCount, previous != current {
            closedLidSuspended = false
        }
        let remaining = keepAwakeRemaining ?? 0
        if remaining == 0 || batteryPlan?.remainingSeconds == 0 { keepAwakeDeadline = nil }
        let eligible = inputs.assertionsAvailable ? eligibleClosedLidBlockers : []
        closedLidLeaseSeconds = ClosedLidPolicy.leaseSeconds(lid: lidState, battery: battery,
            remainingBatterySeconds: batteryPlan?.remainingSeconds,
            suspended: closedLidSuspended || sleepRequestPending || isTerminating || isTooHotForKeepAwake,
            hasEligibleAssertion: !eligible.isEmpty, timerRemaining: remaining)
        // Before the update below, which can release the override at once.
        lidMonitor.update(overrideHeld: closedLidController.hasOutstandingLease, protectionWanted: closedLidLeaseSeconds > 0,
            lid: lidState, closingCausesSleep: inputs.closingLidCausesSleep,
            externalDisplay: inputs.externalDisplayOnline,
            anotherAppAsks: !inputs.assertionsAvailable || blockers.contains(where: \.participatesInEnforcement), now: uptime())
        closedLidController.update(seconds: closedLidLeaseSeconds,
            allowOnBattery: keepAwakeDeadline != nil || eligible.contains {
                closedLidPreferences.permission(for: $0.policyIdentifiers)?.onlyOnExternalPower == false
            },
            protectBattery: batteryPreferences.isEnabled, reserve: batteryPreferences.reservePercentage)
        if closedLidController.hasOutstandingLease {
            idleTimerNeedsRestart = true
        } else if idleTimerNeedsRestart, closedLidLeaseSeconds == 0, !sleepRequestPending {
            idleTimerNeedsRestart = false
            restartIdleTimer()
        }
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
            lastCaptureReadFailed = cameraActivity == .unknown || microphoneActivity == .unknown
            lastCaptureResetReason = reasons.joined(separator: " · ")
            lastCaptureResetAt = lastSampleAt
            Self.logger.notice("Capture quiet window reset: \(self.lastCaptureResetReason, privacy: .public)")
        }
        let sampleUptime = uptime()
        meetingActivity = inputs.meetingActivity
        isMeetingProtected = !meetingClearance.permitsSleep(state: meetingActivity, uptime: sampleUptime)
        isCaptureProtected = !captureClearance.permitsSleep(
            state: captureState, uptime: sampleUptime)

        // Like all other forced sleep, never cut off a call or recording, even
        // if it lets go of the microphone for a moment. Only full samples check
        // the camera and microphone.
        if captureState == .active || meetingActivity == .active { lastCallAt = sampleUptime }
        let isInCall = lastCallAt.map { sampleUptime - $0 < ActivityClearance.quietSeconds } ?? false
        let isLidCloseDue = fullSample && lidMonitor.isDue(now: uptime(), idleSeconds: inputs.idleSeconds) && !isInCall
        let active = activeBlockers
        let snapshot = EnforcerSnapshot(
            idleSeconds: idleSeconds,
            configuredTimeoutSeconds: configuredTimeoutSeconds,
            // While someone else uses the Mac, their settings and policies apply.
            hasActiveBlocker: fullSample && !inputs.anotherUserIsOnConsole && blockers.contains(where: isEnforced),
            isCaptureActive: isCaptureProtected,
            secondsSinceLastSleepAttempt: secondsSinceLastSleepAttempt,
            isPaused: isPaused,
            enforcementDeadlineSeconds: sleepDeadlineSeconds,
            isMeetingProtected: isMeetingProtected,
            batteryIdleSeconds: batteryPlan?.idleSeconds ?? 0,
            batteryIdleLimitSeconds: batteryIdleLimitSeconds,
            isClosedLidProtected: closedLidLeaseSeconds > 0,
            isLidCloseDue: isLidCloseDue && !inputs.anotherUserIsOnConsole
        )
        lastDecision = interactedDuringRelease ? .doNothing : Decider.decide(snapshot)
        if lastDecision == .requestSleep {
            Self.logger.info("Forcing sleep — idle=\(Int(self.idleSeconds), privacy: .public)s timeout=\(Int(self.configuredTimeoutSeconds), privacy: .public)s active-blockers=\(active.count, privacy: .public)")
            performSleepRequest()
        } else if !failedManualSleep && active.isEmpty && batteryPlan?.remainingSeconds != 0 && lidMonitor.dueAt == nil {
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
        if let due = lidMonitor.dueAt, due > uptime() { base = min(base, due - uptime()) }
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
        // Leaving the one-second warning cadence must not postpone the
        // next full sample by another thirty seconds.
        let delay = min(nextPollSeconds, max(0, lastFullSampleUptime + 30 - uptime()))
        pollTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            // A poll can already be due when sleep or quitting begins. It
            // must not restart protection that was just released.
            guard let self, !Task.isCancelled, !self.isSleeping, !self.isTerminating else { return }
            let lidCloseIsDue = self.lidMonitor.dueAt.map { $0 > self.lastFullSampleUptime && $0 <= self.uptime() } ?? false
            if self.uptime() - self.lastFullSampleUptime >= 30 || self.latestInputs == nil || self.keepAwakeRemaining == 0 || lidCloseIsDue {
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
        Lid: \(lidState.rawValue); sleep for closed lid due: \(lidMonitor.dueAt.map { String($0 - uptime()) + "s" } ?? "no"); permission count: \(closedLidPreferences.permissions.count); lease: \(closedLidLeaseSeconds)s
        Keep-awake timer: \(keepAwakeRemaining.map { String($0) + "s" } ?? "off")
        Closed-lid protection active: \(closedLidController.isActive); helper: \(closedLidController.message)
        Last timer change error: \(sleepTimers.failure ?? "none")
        Decision: \(lastDecision)
        Last request sent to macOS: \(lastSleepAttemptAt?.ISO8601Format() ?? "none")
        Last sleep error: \(lastSleepFailure ?? "none")
        Blockers:
        \(assertionsAvailable ? (blockerLines.isEmpty ? "none" : blockerLines) : "unavailable")
        """
    }
}
