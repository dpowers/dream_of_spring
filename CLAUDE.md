# Dream Of Spring

A **menu-bar–only** macOS app that enforces the user's own sleep settings by
neutralising power-management assertions registered by other processes.
It also lets the user grant individual programs permission to continue with
the lid closed, only while they hold an active system-sleep assertion. The user's Energy Saver / Battery
"sleep when inactive for…" preference is the source of truth; Dream Of Spring's
job is to make sure that timer actually fires.

## Keep Awake with Lid Closed

Choose a preset or **Custom…** (1–1440 minutes) to keep the Mac awake on
external power or battery without an app assertion. Reopen the menu to check
for **Keeping awake with lid closed** and the time left before closing the lid.
Keep the Mac ventilated. A new selection restarts the timer from now.
**Cancel Keep Awake** and expiry return control to normal sleep and app policies.
If the lid is closed at that point, the Mac goes to sleep about 15 seconds later,
unless it's in use, for example with an external display or in a call.
System sleep, quitting and an exhausted battery allowance end
the timer. Battery and thermal safeguards still apply.

The deadline uses the enforcer's monotonic clock and lives only in memory.
The timer renews the same short helper lease every two seconds, capped at the
remaining duration unless an app independently qualifies for protection.

## Closed-lid protection

Under **App policies** (or a current blocker), enable **Allow keeping awake with
lid closed**. Permissions persist separately from whitelist policies; existing
whitelists never gain this permission automatically. **Only on external power**
defaults to on and can be disabled per program. Such protection outlasts the
power by 15 seconds (20 in the helper), so that a loose plug doesn't end it.
**Allow up to…** is one limit for both lid positions: once the time without
input reaches it, closed-lid protection ends and ordinary enforcement applies.
Standalone programs offer it together with this permission. With a limit, they
lead to forced sleep once it's reached; it never postpones sleep that another
app's request leads to. An allowed program must hold an
active `PreventUserIdleSystemSleep` or legacy `NoIdleSleepAssertion`. Merely
running, display-sleep assertions, capture and meeting detection do not qualify.
App helpers inherit the containing app's identity. A system service such as
WebKit's audio process counts as the app macOS holds responsible for it. Standalone programs and
backup daemons can be selected by their exact resolved executable path; without
a time limit, these additional rows do not broaden ordinary forced-sleep enforcement.

An assertion that a standalone program holds for another process
(`AssertionOnBehalfOfPID`) isn't listed if that process has a row itself, unless
the program's own permission is what protects the Mac. Without such a row it is
listed, because nothing else represents it (`caffeinate -w`). coreaudiod asserts
for every app that has audio open. Those assertions count as the app's own
("Using audio") in ordinary enforcement and its policies, unless the app already
has a row, but never qualify for closed-lid protection. Standalone programs that
only hold a display assertion, and `PreventSystemSleep`, are listed for
information, as are background parts of macOS (Handoff, contact syncing), even
those with a bundle ID or an app bundle. On battery power macOS ignores
`PreventSystemSleep`, so it isn't listed then. None of these leads to forced sleep, but
an app's policy still counts when another app's request would. While macOS
prepares an update (`isForMacOSUpdate`), only the battery limit and finishing a
lid close do.

`ClosedLidPreferences` stores permissions; `ClosedLidPolicy` determines eligibility.
Permission plus an assertion vetoes ordinary enforcement, but never the battery
deadline. Missing lid, battery or assertion readings release protection, as do
critical heat and a charge of 3% or less on battery power, even with battery
protection off: the override would also block the sleep macOS uses to save its
state before the battery runs out. With
saved permissions, lightweight assertion/battery/input polling runs every two
seconds; expensive power-settings and capture reads stay at thirty seconds.
Check the menu for active protection before closing the lid.

Dream Of Spring registers its privileged background helper at startup using
`SMAppService`. In **System Settings → General → Login Items & Extensions**,
turn on **Dream Of Spring** under **Background App Activity** to enable
closed-lid protection and changes to sleep timers. Reading timers and requesting ordinary sleep work independently
of that approval. **Launch at Login** is a separate, optional login item.

The app checks both registrations when the menu opens and during polling.
While approval is pending, the first menu item opens Login Items. If an app
or timer is requesting protection and the helper is unavailable or reports a
failure, the menu bar icon changes to a warning triangle. Startup never opens
Settings. An enabled registration alone does not confirm closed-lid
protection. Wait for the helper to acknowledge the request before closing the
lid. **Copy Sleep Diagnostics** includes sleep request errors, timer
change errors and the login item state. Unavailable readings are distinct from a successful
check that found no apps blocking sleep.

The helper's `BundleProgram` and Mach service plist are embedded in
the app by `scripts/build-lid-helper.sh` and signed before the enclosing app.
Both XPC peers check the signing identity/team; the helper accepts only the
console user's signed app and exposes fixed operations, not arbitrary commands.
The final Developer ID signing step must explicitly set the helper identifier
to `art.gardenplanner.Dream-Of-Spring.LidHelper`. Re-signing a standalone
executable otherwise defaults to its filename. The release script checks the
XPC requirement on every architecture before installation.

If **Keep Awake timed out** appears, keep the lid open. Choose **Retry Keep
Awake** to try again without restarting the timer. If the helper still
doesn't respond, choose **Repair Helper…** at the top of the menu and
confirm. This replaces the helper registration, which can still refer to
an older build after an update. If Settings opens, allow background activity
and check the menu again for active protection before closing the lid.

For older builds that lack this menu action, quit Dream Of Spring and run
`open "/Applications/Dream Of Spring.app" --args --repair-helper`. This
removes an enabled registration before normal startup registers the installed
helper. macOS may require renewed approval in Login Items. If approval is
already pending, the command leaves the registration alone.

Replacing the app does not stop the running root helper (launchd keeps the old
process alive from the deleted file), so the helper polls its own executable's
identity each second (`HelperUpdateMonitor`). Once a replacement has been stable
for three polls it restores sleep and exits; `KeepAlive` starts the new binary.
It exits even if restoration fails, leaving the journal for the new helper's
startup recovery. Every file the helper compiles must also be listed in the
build phase's input paths, or Xcode's script sandbox denies the read.

The helper's launchd `ProcessType` is `Interactive`. As a `Background` job it was
starved under CPU load: `pmset` timed out, and protection dropped or couldn't be
undone. launchd reads the plist when the helper is registered, so an existing
installation may need `--repair-helper` or a restart to pick up a change to it.

`BoundedCommand` uses `posix_spawn`, not Foundation's `Process`, which leaks a
descriptor and memory per run on a dispatch queue. That once left the helper
unable to start `pmset`, with sleep disabled. As a second line of defense, the
helper exits after 30 consecutive failed restorations. The journal stays, so the
process that `KeepAlive` starts restores sleep first.

macOS checks the lid only when it moves or when power or displays change, not
when `disablesleep` is cleared. So if protection ends with the lid closed (timer,
unplugging, an app finishing, heat or low battery), Dream Of Spring requests
sleep itself. `ClosedLidSleepMonitor` waits 15 seconds for protection to resume
and acts only if our own override was in force with the lid closed, no external
display is online and nobody has used the Mac for 15 seconds. It reads displays
directly because the kernel doesn't reliably update `AppleClamshellCausesSleep`
when one is connected or disconnected with the lid closed, or when another utility
stops allowing closed-lid use. A "no" without a display counts only while an app
is asking to keep the Mac awake. Opening the lid, a
missing reading or any sleep in between cancels it. Like closing the lid, this
ignores pauses, policies and the sleep timer, but it waits until no camera,
microphone or meeting has been seen in use for two minutes. Dark wakes and other apps' overrides never trigger
it. This runs in the app, which can read displays and calls. If the app itself
quits or crashes with the lid closed, the helper only restores normal sleep.

macOS also drops an idle sleep that comes due while sleep is disabled, and
doesn't schedule another when it's allowed again. When protection ends, the app
holds an idle-sleep assertion for a second (`SleepActuator.restartIdleSleepTimer`):
its release makes `powerd` restart the timer with the time that's left.

Public idle assertions do not override lid closure. The helper uses `pmset -a
disablesleep` for a renewable lease of at most ten seconds. This system-wide
override can suppress **Apple menu → Sleep**. To sleep manually, cancel any
Keep Awake timer and turn off closed-lid protection for any active apps first.
Screens can still sleep.
The helper checks battery protection independently (falling back to
`HIDIdleTime` if the event-state counters read zero in its session-less context), drops protection when a
condition above no longer holds, and restores sleep on disconnect, expiry,
termination and startup recovery. A changed power source alone isn't a reason:
macOS checks a closed lid when a charger is connected, so even a brief gap would
put a protected Mac to sleep. The app and the helper read the kernel's own flag
(`SleepDisabled` on `IOPMrootDomain`), not `pmset -g`, which shows the saved
preference. A durable root-owned journal under
`/var/db/art.gardenplanner.Dream-Of-Spring` records ownership before setting the
override. Existing sleep-disable settings belonging to another utility are
rejected. Concurrent utilities writing the same global flag cannot be reliably
distinguished and should not be used together.

Sleep requests wait for the helper to acknowledge restoration. If the helper
becomes unreachable after confirming a lease, the app waits for the maximum
lease duration and checks the system sleep flag directly. Failed restoration
is retried and shown in the menu. After a delayed release the app samples input,
power, calls, capture and policies again before requesting automatic sleep.
Helper cleanup is independent of the existing
120-second sleep retry cooldown. Automated tests inject the helper transport and
power-setting backend and never change the real sleep setting. Physical lid-close
behavior, on AC and battery with no external monitor, requires a manual hardware
check; a successful setting write alone is not proof of continued execution.

## Sleep timers

macOS System Settings no longer exposes the idle **system**-sleep timer on
laptops (only display sleep), yet it is the timer Dream Of Spring enforces.
The **Sleep Timers** submenu shows and sets it per power source (battery /
power adapter). Reading uses unprivileged `pmset -g custom`
(`SleepTimerSettings.parse`); writing goes through the same privileged helper
as one more fixed operation, `setSleepTimer(minutes:source:)`, which runs only
`pmset -b|-c sleep N` with N validated to 0…1440 and verifies the result.
`SleepTimerSettings.swift` is compiled into both the app and the helper. A
successful change triggers an immediate enforcement tick. Changes require the
helper's Login Items approval; after an app update, an old helper process that
lacks the operation fails the XPC call until it restarts. Tests inject the
transport and never change real settings.

Battery reserve protection is an explicit exception. It is enabled by default
with a 20% reserve target (configurable from 15–30% in the menu). On internal
battery power, the default maximum times without human input are:

- Above 20%, through 30%: 30 minutes, shortened by estimated time to the reserve.
- Above 10%, through 20%: 10 minutes.
- Above 5%, through 10%: 3 minutes.
- At or below 5%: 1 minute.

Changing the reserve shifts the first two bands; the 10% and 5% emergency bands
stay fixed. The reserve is a best-effort target, not a guaranteed charge floor.
Adaptive estimates retain at least ten minutes of utility after interaction.
They require three minutes of charge samples. Charge is reported in whole
points, so a one-point drop counts only across nine minutes or more; a shorter
span needs two. The faster of the recent three-minute and rolling ten-minute
rates wins. Charge
increases, external power, missing data, and gaps over 90 seconds reset the
estimate. Within an unattended episode an estimate can only tighten a deadline.
A missing reading suspends enforcement while preserving the earlier deadline.

These limits override Never, pauses, whitelist policies, capture, meeting
protection, and the absence of visible app assertions. Shorter normal sleep
deadlines still apply. Disabling protection or switching to AC restores normal
rules. An unavailable battery reading suppresses the override until recovery.
`BatteryPreferences` persists the switch and target; `BatteryProtection` owns
the pure budget, drain estimator, and human-activity tracker.

Hardware input counts and idle durations come from Quartz's HID event-state
table, without event taps or reading key contents. The battery timer uses a
continuous monotonic clock that includes sleep. While the app runs, only a new
hardware input count renews the allowance; background wake and HID idle-counter
resets cannot do so. A full wake instead floors the deadline at sixty seconds
(`BatteryProtection.noteWake`), so opening the lid on an expired allowance shows
the warning rather than sleeping before a key can be pressed. Switching from
external power to battery does the same, because idle time on external power used
none of the battery. The input count distinguishes ordinary synthetic session events, not
malicious software impersonating hardware. Remote-control tools may report
input differently. Normal enforcement still uses the existing HIDIdleTime.

The last minute shows a nonactivating warning panel over other applications.
Keyboard/pointer input dismisses it and renews the allowance. It adds no grace
of its own: startup or a charge drop past an already-expired deadline can request
sleep immediately. Power-source notifications and wake notifications trigger fresh
reads; full polling runs every 30 seconds, with lightweight battery/input polls
each second during the warning. The existing 120-second actuator retry cooldown
still applies if macOS does not stay asleep. Tests never invoke the real actuator.

The implementation in v1 follows the phases described in `PLAN.md`. App
Sandbox is **off** (personal-use, not Mac App Store); the actuator calls
`IOPMSleepSystem` directly from the GUI process. Only the optional closed-lid
override and changes to sleep timers use the privileged helper described above.

## Layout

The Xcode project lives one directory below the repo root and the path
contains spaces, so always quote it.

```
dream_of_spring/                          ← repo root (this file)
└── Dream Of Spring/                      ← Xcode project root
    ├── Dream Of Spring.xcodeproj
    ├── Dream Of Spring/                  ← app target sources
    │   ├── Dream_Of_SpringApp.swift      ← @main, AppKit status item, dynamic icon
    │   ├── SleepEnforcer.swift           ← @Observable; 30s poll loop, decision + actuation
    │   ├── PowerInfo.swift               ← IOKit reads (idle, assertions) + pmset shell-out
    │   ├── CaptureActivity.swift         ← camera/mic in-use reads (CoreMediaIO + CoreAudio)
    │   ├── SleepActuator.swift           ← IOPMSleepSystem wrapper
    │   ├── Decider.swift                 ← pure: snapshot → action (unit-tested)
    │   ├── Whitelist.swift               ← UserDefaults-backed sleep policy per app
    │   ├── LaunchAtLogin.swift           ← SMAppService wrapper
    │   ├── MenuContent.swift             ← native menu snapshot built on opening
    │   └── Assets.xcassets
    ├── Dream Of SpringTests/             ← Swift Testing (`import Testing`, `@Test`)
    └── Dream Of SpringUITests/           ← XCTest UI tests
```

Source folders use Xcode's **file-system synchronized groups**
(`PBXFileSystemSynchronizedRootGroup`). Drop new `.swift` files into the right
folder and Xcode picks them up — do **not** hand-edit `project.pbxproj` to
register sources.

The status menu uses an AppKit `NSMenu` populated in `menuNeedsUpdate`, because
AppKit forbids changing items in `menuWillOpen`. Keep its items stable during
tracking: reactive rebuilds from the sleep monitor can
dismiss nested submenus. Status text and checkmarks refresh on the next opening;
actions read current model state, and monitoring continues while the menu is
open. The status icon observes the model separately from the menu.

## Build & test

Run `./scripts/release.sh` from the repository root to build with Xcode,
sign the app and helper with Developer ID Application, and install into
`/Applications`. This local release skips notarization and ZIP creation.
The installer quits the running app after staging the replacement. Launch
the new version with `open "/Applications/Dream Of Spring.app"`.

Run from `Dream Of Spring/` (the directory containing `.xcodeproj`):

```sh
# Build
xcodebuild -project "Dream Of Spring.xcodeproj" -scheme "Dream Of Spring" build

# Unit + UI tests (macOS, no destination needed for a Mac-only app)
xcodebuild -project "Dream Of Spring.xcodeproj" -scheme "Dream Of Spring" test

# Run the built app
open "$(xcodebuild -project 'Dream Of Spring.xcodeproj' -scheme 'Dream Of Spring' -showBuildSettings 2>/dev/null | awk '/ BUILT_PRODUCTS_DIR /{print $3}')/Dream Of Spring.app"
```

## Project settings worth knowing

- **Bundle ID:** `art.gardenplanner.Dream-Of-Spring`
- **Deployment target:** macOS 26.0 — feel free to use the latest SwiftUI / Observation / Swift Concurrency APIs
- **Swift:** 5.0 with `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` (everything is MainActor unless explicitly opted out via `nonisolated` or another global actor). Pure value types and pure functions are marked `nonisolated` (e.g. `Decider`, `EnforcerSnapshot`, `EnforcerAction`) to keep them callable from tests and Sendable contexts.
- **App Sandbox:** **OFF** (`ENABLE_APP_SANDBOX = NO`). Required so `IOPMSleepSystem` can open an IOKit user-client to `IOPMrootDomain`. Do not re-enable without first introducing a privileged helper.
- **`LSUIElement`:** ON via `INFOPLIST_KEY_LSUIElement = YES` — no Dock icon, no app menu, menu-bar only.
- **Hardened Runtime:** ON
- **Versioning:** calver — the "Stamp version with build date" run-script
  phase overwrites `CFBundleShortVersionString` with the build date
  (`YYYY-MM-DD`) and `CFBundleVersion` with `YYYY.MM.DD` (macOS allows only
  period-separated integers in that key). The phase runs every build
  (`alwaysOutOfDate`), and because it mutates the generated Info.plist,
  every build re-processes the plist and re-signs the app — a no-change
  rebuild is never a no-op; accepted cost, don't try to optimize it away
  with a write-on-change guard (the plist gets reset to the placeholders
  each build, so the guard never converges). The `MARKETING_VERSION` /
  `CURRENT_PROJECT_VERSION` build settings never ship, but they seed the
  generated Info.plist's version keys that the stamp's `Set` requires —
  deleting them fails the build. The menu shows the version as "Version …"
  above Quit.
- **Tests:** unit target uses Swift Testing (`#expect`, `@Test`); UI target uses XCTest. The test host shares the installed app's bundle ID, so pass `MemoryDefaults` to anything that stores preferences: `.standard` is the user's real settings, and named suites leave files in `~/Library/Preferences`. UI tests quit a running installed copy. Run with `xcodebuild … test -only-testing:"Dream Of SpringTests"` to skip the slower UI tests.
- **Logging subsystem:** `art.gardenplanner.dream-of-spring`. Stream with `log stream --predicate 'subsystem == "art.gardenplanner.dream-of-spring"'`.

## How the app actually works (mental model)

The system already knows *when* the Mac should sleep (the user's configured
idle timeout from System Settings → Battery / Energy Saver). The problem
Dream Of Spring solves is that other processes register `IOPMAssertion`s
that suppress that timer indefinitely. The app:

1. Polls every **30 s** on `MainActor` (single `Task` loop in `SleepEnforcer`).
2. Each tick, builds an `EnforcerSnapshot` and runs the pure `Decider.decide(_:)`.
   Any camera or microphone in active use anywhere on the system is a
   **global veto** — call apps (FaceTime, Meet, Zoom) hold their keep-awake
   assertions via daemons (`avconferenced`, `coreaudiod`) that never appear
   in the blocker list, so the whitelist cannot protect a live call; the
   capture veto does. A power assertion named like a call
   (WebRTC, screen sharing, VoIP, call in progress; `MeetingActivity`) is a second veto for
   camera-off calls. A meeting app merely running is deliberately not one;
   an always-allow policy protects an app while it holds its own assertion.
3. If the decider says `.requestSleep`, calls `SleepActuator.sleepNow()`,
   which is `IOPMFindPowerManagement` + `IOPMSleepSystem` — the same path
   `pmset sleepnow` uses. This sleep request overrides
   `PreventUserIdleSystemSleep` assertions because it's user-initiated, not
   idle-driven.
   While another user is on the console, only battery protection acts, because
   that user's own settings and policies apply.
4. After firing, a 120 s cooldown suppresses retry. A 15 s grace window past
   the configured timeout absorbs measurement skew between the OS and our
   `HIDIdleTime` read.

Worst-case latency past the configured timeout: poll (≤30 s) + grace (15 s)
= ~45 s. Within the "minute or so" tolerance.

### IOKit surface used

- **Configured system-sleep timer:** shells out to `pmset -g`, parses the
  `sleep` line. While the app has an acknowledged lease awaiting release,
  `pmset -g` may only show `SleepDisabled`, so the app reads the active
  profile from `pmset -g custom`. App-side reads go through `BoundedCommand`, never
  `Process.waitUntilExit()`, which spins the main run loop (re-entering
  `tick()`) and has no timeout. `IOPMCopyPMPreferences` is **not** surfaced in the Swift
  IOKit module on macOS 26 — don't try to call it. (`pmset -g` already
  resolves to the active power source for us.)
- **Real user idle time:** `IOHIDSystem` registry property `HIDIdleTime`
  (nanoseconds). Robust; no `CGEventType.any` enum-cast hazards.
- **Who is holding sleep awake:** `IOPMCopyAssertionsByProcess`, filtered to
  the idle system- and display-sleep types (current and legacy names) and
  `PreventSystemSleep`, with level > 0.
- **Force sleep:** `IOPMFindPowerManagement(kIOMainPortDefault)` →
  `IOPMSleepSystem(port)` → `IOServiceClose(port)`.
- **Camera in use:** CoreMediaIO — enumerate `kCMIOHardwarePropertyDevices`,
  check `kCMIODevicePropertyDeviceIsRunningSomewhere` on each.
- **Microphone in use:** CoreAudio per-process objects —
  `kAudioHardwarePropertyProcessObjectList` +
  `kAudioProcessPropertyIsRunningInput` (macOS 14+). Deliberately *not*
  `kAudioDevicePropertyDeviceIsRunningSomewhere`, which false-positives on
  combo input/output devices (AirPods, USB headsets) during playback-only
  use. Neither read triggers a TCC camera/mic permission prompt.
- **Run-state hardcoded keys** (because Swift's IOKit import drops the CFSTR
  macros): `"AssertType"`, `"AssertLevel"`, `"AssertName"`,
  `"PreventUserIdleSystemSleep"`. See `PowerInfo.swift` for the canonical list.

### What is *intentionally not* handled

- Display sleep itself — not enforced. Display assertions are included in
  ordinary blocker detection because they transitively prevent system idle
  sleep, but they never qualify for closed-lid protection.
- `PreventSystemSleep` (`caffeinate -s`, kernel / I/O subsystem) — listed in the
  menu but never a reason to force sleep. A request made for another app can fail
  while it's held; we log and back off via the cooldown rather than escalating.
- Releasing other processes' assertions — only the owning process can; we
  don't try.
- Killing offending processes — `powerd` itself holds
  `PreventUserIdleSystemSleep` ("Prevent sleep while display is on"), so any
  kill-the-offenders approach would fight macOS itself.

## Conventions

- Pure value types and pure functions live as `nonisolated` to opt out of
  the project's MainActor default — this keeps them callable from tests and
  Sendable contexts.
- Match the Xcode template's file header comment style for new Swift files
  (the `//  Filename.swift` block at the top) — it keeps diffs against
  Xcode-generated files clean.
- Keep the Swift Testing style for unit tests (`import Testing`, `@Test func …`),
  not XCTest, unless the test specifically needs XCTest features.
- IOKit string-key constants are hardcoded in `PowerInfo.swift` rather than
  imported from headers — Swift's IOKit module is inconsistent about which
  `kIOPM*Key` constants it surfaces across SDK versions.
