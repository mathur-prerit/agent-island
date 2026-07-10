# Auto-expand Island on Waiting Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Auto-expand the floating island panel whenever any agent session is waiting for input, configurably (on by default), without ever fighting a manual collapse click or clobbering the user's saved expand/collapse preference.

**Architecture:** A new pure, AppKit-free `AutoExpandState` enum (in `AgentIslandCore`, fully unit-testable) encodes the whole decision — when to force-expand, when to auto-collapse, and what a manual header click should do in each state. `IslandPanel` (AppKit, `AgentIslandApp` target) holds one instance of this state and a persisted `manualExpanded` preference, computing `isExpanded = manualExpanded || autoExpandState == .forced` everywhere it currently reads the old `expanded` property. `AppController` adds one new `UserDefaults` bool + menu checkbox (mirroring the existing "Keep Mac awake" toggle) and calls `island.updateAutoExpand(...)` once per 3s refresh tick, right where `waiting` is already computed.

**Tech Stack:** Swift, SwiftPM, AppKit (`NSPanel`/`NSMenuItem`), `UserDefaults`. Pure logic tested via the repo's framework-free `AgentIslandSelfTest` binary; AppKit wiring verified by build + by-eye (this target isn't linked into the self-test binary — see File Structure).

Spec: `docs/superpowers/specs/2026-07-10-auto-expand-on-waiting-design.md`

---

## File Structure

- **Create:** `Sources/AgentIslandCore/AutoExpandState.swift` — the pure decision enum. New file because it's a self-contained, independently-testable unit, matching this codebase's established pattern of small single-purpose Core files (`DisplayPriority.swift`, `TranscriptClock.swift`).
- **Modify:** `Sources/AgentIslandApp/IslandPanel.swift` — rename the stored `expanded` property to `manualExpanded`, add the transient `autoExpandState` property + `isExpanded` computed property + `updateAutoExpand(anyWaiting:enabled:)` method, rewrite `toggleCollapsed()` to consult `AutoExpandState.afterHeaderClick`, and swap every remaining read of `expanded` for `isExpanded`.
- **Modify:** `Sources/AgentIslandApp/main.swift` — add the `islandAutoExpandOnWaiting` UserDefaults key + `autoExpandOnWaitingEnabled()` helper (mirrors `soundCueEnabled`) + `toggleAutoExpandOnWaiting()` action + the menu checkbox item, and one call to `island.updateAutoExpand(...)` in `refresh()`.
- **Test:** `Sources/AgentIslandSelfTest/main.swift` — new checks for `AutoExpandState.next` and `AutoExpandState.afterHeaderClick`. `IslandPanel`/`AppController` themselves are AppKit classes in the `AgentIslandApp` executable target, which `AgentIslandSelfTest` does NOT depend on (see `Package.swift` — the self-test target links `AgentIslandCore`, `PersonaKit`, `HookInstall`, `AgentIslandDaemon`, `AgentIslandThemes`, `AgentIslandCLICore`, never `AgentIslandApp`), so their wiring is verified by `swift build` succeeding + the by-eye steps in Task 4, exactly how `IslandPanel`/`AppController` are verified elsewhere in this codebase today.

---

## Task 1: `AutoExpandState` — pure decision logic

**Files:**
- Create: `Sources/AgentIslandCore/AutoExpandState.swift`
- Test: `Sources/AgentIslandSelfTest/main.swift`

- [ ] **Step 1: Create the type with deliberately-wrong stub logic (so it compiles and the tests below can run and fail)**

Write `Sources/AgentIslandCore/AutoExpandState.swift`:

```swift
import Foundation

/// Pure (no-AppKit) decision logic for auto-expanding the floating island when a session is
/// waiting for input. Kept separate from `IslandPanel` (which owns the actual AppKit
/// show/hide/resize) so the state machine is exhaustively self-testable — mirrors this codebase's
/// established split between pure state derivation (`StateEngine`, `OpenCodeState`) and thin
/// AppKit plumbing in the App target.
///
/// Requirements this encodes (see docs/superpowers/specs/2026-07-10-auto-expand-on-waiting-design.md):
///   - Force the panel open while ANY session is waiting (setting on), but never touch the user's
///     own persisted expand/collapse preference.
///   - Auto-collapse back down once nothing is waiting anymore — but only what auto-expand itself
///     forced open; a manually-expanded panel is left exactly as the user set it.
///   - A manual collapse click WHILE auto-expand is holding the panel open must stick — never
///     re-forced open again on the next refresh tick — until the waiting condition fully clears
///     (a quiet moment), at which point a FUTURE wait can trigger fresh.
public enum AutoExpandState: Equatable, Sendable {
    case idle
    case forced
    case dismissedThisEpisode

    /// What the state should become on this refresh tick.
    public static func next(current: AutoExpandState, anyWaiting: Bool, enabled: Bool,
                            manuallyExpanded: Bool) -> AutoExpandState {
        .idle   // WRONG on purpose — Step 4 implements the real logic
    }

    /// What a header click should do while in this state. Returns the state AFTER the click, and
    /// whether the click should ALSO flip (and persist) the user's manual preference.
    public static func afterHeaderClick(current: AutoExpandState,
                                        manuallyExpanded: Bool) -> (next: AutoExpandState, shouldToggleManual: Bool) {
        (current, true)   // WRONG on purpose — Step 4 implements the real logic
    }
}
```

- [ ] **Step 2: Write the failing tests**

Open `Sources/AgentIslandSelfTest/main.swift`. Find this line near the end of the file:

```swift
// Tidy up every fixture / install-root / scratch dir built above. (Top-level `defer` would be skipped
```

Insert the following block immediately BEFORE it:

```swift
// =====================================================================================
// AutoExpandState: pure decision logic for auto-expanding the island when waiting.
// =====================================================================================
check(AutoExpandState.next(current: .idle, anyWaiting: true, enabled: true, manuallyExpanded: false) == .forced,
      "AutoExpandState.next: idle -> forced when enabled + waiting + not manually expanded")
check(AutoExpandState.next(current: .forced, anyWaiting: true, enabled: false, manuallyExpanded: false) == .idle,
      "AutoExpandState.next: disabled -> idle even while waiting (never forces, auto-collapses)")
check(AutoExpandState.next(current: .forced, anyWaiting: false, enabled: true, manuallyExpanded: false) == .idle,
      "AutoExpandState.next: waiting cleared -> idle (auto-collapse)")
check(AutoExpandState.next(current: .idle, anyWaiting: true, enabled: true, manuallyExpanded: true) == .idle,
      "AutoExpandState.next: already manually expanded -> idle (auto-expand has nothing to force)")
check(AutoExpandState.next(current: .dismissedThisEpisode, anyWaiting: true, enabled: true, manuallyExpanded: false) == .dismissedThisEpisode,
      "AutoExpandState.next: dismissed stays dismissed while waiting continues (no re-forcing)")
check(AutoExpandState.next(current: .dismissedThisEpisode, anyWaiting: false, enabled: true, manuallyExpanded: false) == .idle,
      "AutoExpandState.next: dismissed resets to idle once waiting fully clears")
check(AutoExpandState.next(current: .forced, anyWaiting: true, enabled: true, manuallyExpanded: false) == .forced,
      "AutoExpandState.next: forced stays forced tick-over-tick while conditions still hold")

let click1 = AutoExpandState.afterHeaderClick(current: .forced, manuallyExpanded: false)
check(click1.next == .dismissedThisEpisode && click1.shouldToggleManual == false,
      "AutoExpandState.afterHeaderClick: clicking a forced-only panel dismisses it, does NOT touch the manual preference")
let click2 = AutoExpandState.afterHeaderClick(current: .idle, manuallyExpanded: false)
check(click2.next == .idle && click2.shouldToggleManual == true,
      "AutoExpandState.afterHeaderClick: idle -> ordinary manual toggle (persist)")
let click3 = AutoExpandState.afterHeaderClick(current: .idle, manuallyExpanded: true)
check(click3.next == .idle && click3.shouldToggleManual == true,
      "AutoExpandState.afterHeaderClick: a manually-expanded panel collapses normally (persist)")
let click4 = AutoExpandState.afterHeaderClick(current: .forced, manuallyExpanded: true)
check(click4.next == .forced && click4.shouldToggleManual == true,
      "AutoExpandState.afterHeaderClick: forced + already manually expanded -> ordinary manual toggle (not solely auto-expand's doing)")
let click5 = AutoExpandState.afterHeaderClick(current: .dismissedThisEpisode, manuallyExpanded: false)
check(click5.next == .dismissedThisEpisode && click5.shouldToggleManual == true,
      "AutoExpandState.afterHeaderClick: clicking an already-dismissed panel again is an ordinary manual toggle")

```

- [ ] **Step 3: Run the tests and confirm they fail against the stub**

Run: `swift build && swift run AgentIslandSelfTest 2>&1 | grep -E "FAIL|ALL PASS|FAILURES"`

Expected: several `FAIL - AutoExpandState...` lines (the stub always returns `.idle` / `(current, true)`, which is wrong for most of the checks above), and a final `FAILURES: N of 508` line (not `ALL PASS`).

- [ ] **Step 4: Implement the real logic**

Replace the two stub function bodies in `Sources/AgentIslandCore/AutoExpandState.swift`:

```swift
    public static func next(current: AutoExpandState, anyWaiting: Bool, enabled: Bool,
                            manuallyExpanded: Bool) -> AutoExpandState {
        guard enabled, anyWaiting else { return .idle }
        if current == .dismissedThisEpisode { return .dismissedThisEpisode }
        if manuallyExpanded { return .idle }
        return .forced
    }

    public static func afterHeaderClick(current: AutoExpandState,
                                        manuallyExpanded: Bool) -> (next: AutoExpandState, shouldToggleManual: Bool) {
        if current == .forced, !manuallyExpanded {
            return (.dismissedThisEpisode, false)
        }
        return (current, true)
    }
```

(Leave the doc comments above each function as written in Step 1 — only the two function bodies change.)

- [ ] **Step 5: Run the tests and confirm they pass**

Run: `swift build && swift run AgentIslandSelfTest 2>&1 | tail -3`

Expected: `ALL PASS — 508 checks`

- [ ] **Step 6: Commit**

```bash
git add Sources/AgentIslandCore/AutoExpandState.swift Sources/AgentIslandSelfTest/main.swift
git commit -m "feat(island): add pure AutoExpandState decision logic

Co-Authored-By: Claude Fable 5 <noreply@anthropic.com>"
```

---

## Task 2: Wire `IslandPanel` to `AutoExpandState`

**Files:**
- Modify: `Sources/AgentIslandApp/IslandPanel.swift:20-336`

This task is AppKit code in the `AgentIslandApp` executable target, which `AgentIslandSelfTest` does not link — verify with `swift build` (must succeed) now, and by-eye in Task 4 once the App wiring (Task 3) is also in place. There is no intermediate red/green step here; the change is a mechanical property rename + swap-in of the new pure type, not new decision logic (that's already tested in Task 1).

- [ ] **Step 1: Rename the stored property and add the new state**

In `Sources/AgentIslandApp/IslandPanel.swift`, change line 28 from:

```swift
    private var expanded: Bool
```

to:

```swift
    private var manualExpanded: Bool
    private var autoExpandState: AutoExpandState = .idle
    /// What the panel currently shows: the user's own persisted preference, OR auto-expand
    /// currently forcing it open. Never persisted itself — only `manualExpanded` is.
    private var isExpanded: Bool { manualExpanded || autoExpandState == .forced }
```

- [ ] **Step 2: Update `init()` to set the renamed property**

Change line 77 from:

```swift
        expanded = UserDefaults.standard.bool(forKey: IslandPanel.expandedKey)  // default false = collapsed
```

to:

```swift
        manualExpanded = UserDefaults.standard.bool(forKey: IslandPanel.expandedKey)  // default false = collapsed
```

- [ ] **Step 3: Rewrite `toggleCollapsed()` to consult `AutoExpandState.afterHeaderClick`**

Change lines 159-163 from:

```swift
    @objc private func toggleCollapsed() {
        expanded.toggle()
        UserDefaults.standard.set(expanded, forKey: IslandPanel.expandedKey)
        render()
    }
```

to:

```swift
    @objc private func toggleCollapsed() {
        let click = AutoExpandState.afterHeaderClick(current: autoExpandState, manuallyExpanded: manualExpanded)
        autoExpandState = click.next
        if click.shouldToggleManual {
            manualExpanded.toggle()
            UserDefaults.standard.set(manualExpanded, forKey: IslandPanel.expandedKey)
        }
        render()
    }

    /// Called once per refresh tick (from `AppController.refresh()`) with whether any session is
    /// currently waiting for input and whether the feature is enabled (the setting AND the island
    /// itself being shown). All the decision logic lives in `AutoExpandState`; this just applies it.
    func updateAutoExpand(anyWaiting: Bool, enabled: Bool) {
        let next = AutoExpandState.next(current: autoExpandState, anyWaiting: anyWaiting,
                                        enabled: enabled, manuallyExpanded: manualExpanded)
        guard next != autoExpandState else { return }
        autoExpandState = next
        render()
    }
```

- [ ] **Step 4: Swap every remaining read of `expanded` for `isExpanded`**

Three call sites, all in `Sources/AgentIslandApp/IslandPanel.swift`:

In `updateTicker()`, change:

```swift
        let needs = expanded && !IslandAnimations.reduceMotion && rowViews.values.contains { $0.isAnimating }
```

to:

```swift
        let needs = isExpanded && !IslandAnimations.reduceMotion && rowViews.values.contains { $0.isAnimating }
```

In `headerTitle()`, change:

```swift
        let chevron = expanded ? "▾" : "▸"
```

to:

```swift
        let chevron = isExpanded ? "▾" : "▸"
```

and change:

```swift
        if expanded {
```

to:

```swift
        if isExpanded {
```

In `render()`, change:

```swift
        scrollView.isHidden = !expanded
```

to:

```swift
        scrollView.isHidden = !isExpanded
```

In `resizeAndReposition()`, change:

```swift
        scrollHeight.constant = expanded ? min(rowsContentHeight, maxRowsHeight) : 0
```

to:

```swift
        scrollHeight.constant = isExpanded ? min(rowsContentHeight, maxRowsHeight) : 0
```

- [ ] **Step 5: Build to confirm no remaining references to the old `expanded` property**

Run: `swift build 2>&1 | tail -20`

Expected: `Build complete!` with no errors (a leftover reference to the removed `expanded` property would be a compile error — `Cannot find 'expanded' in scope` — since the stored property no longer exists under that name).

- [ ] **Step 6: Commit**

```bash
git add Sources/AgentIslandApp/IslandPanel.swift
git commit -m "feat(island): wire IslandPanel to AutoExpandState

Co-Authored-By: Claude Fable 5 <noreply@anthropic.com>"
```

---

## Task 3: `AppController` setting, menu item, and refresh() wiring

**Files:**
- Modify: `Sources/AgentIslandApp/main.swift:30, 266, 300, 545-559, 586-589`

Also AppKit-only; verify with `swift build` now, by-eye in Task 4.

- [ ] **Step 1: Add the UserDefaults key next to `keepAwakeKey`**

In `Sources/AgentIslandApp/main.swift`, immediately after this existing line (around line 30):

```swift
    private let keepAwakeKey = "islandKeepAwake"   // UserDefaults bool; default off
```

add:

```swift
    private let autoExpandOnWaitingKey = "islandAutoExpandOnWaiting"   // UserDefaults bool; ABSENT key = on (default true)
```

- [ ] **Step 2: Add the `autoExpandOnWaitingEnabled()` helper and the toggle action**

In `Sources/AgentIslandApp/main.swift`, find the existing `soundCueEnabled` helper:

```swift
    /// Whether a specific lifecycle cue (start/waiting/finished/failed) is enabled. Default ON when
    /// unset, so the master toggle alone yields the full set; the per-cue flags only subtract.
    private func soundCueEnabled(_ key: String) -> Bool {
        let k = AppController.soundCueKeyPrefix + key
        if UserDefaults.standard.object(forKey: k) == nil { return true }
        return UserDefaults.standard.bool(forKey: k)
    }
```

Immediately after it, add:

```swift

    /// Whether auto-expand-on-waiting is enabled. Default ON when unset (mirrors `soundCueEnabled`'s
    /// absent-key idiom — this setting should help by default, unlike `keepAwakeKey` which is opt-in).
    private func autoExpandOnWaitingEnabled() -> Bool {
        if UserDefaults.standard.object(forKey: autoExpandOnWaitingKey) == nil { return true }
        return UserDefaults.standard.bool(forKey: autoExpandOnWaitingKey)
    }

    @objc private func toggleAutoExpandOnWaiting() {
        UserDefaults.standard.set(!autoExpandOnWaitingEnabled(), forKey: autoExpandOnWaitingKey)
        refresh()
    }
```

- [ ] **Step 3: Add the menu checkbox item next to "Keep Mac awake"**

In `Sources/AgentIslandApp/main.swift`, find:

```swift
        let keepAwakeToggle = NSMenuItem(title: "Keep Mac awake", action: #selector(toggleKeepAwake), keyEquivalent: "")
        keepAwakeToggle.target = self; keepAwakeToggle.isEnabled = true
        keepAwakeToggle.state = UserDefaults.standard.bool(forKey: keepAwakeKey) ? .on : .off
        menu.addItem(keepAwakeToggle)
```

Immediately after `menu.addItem(keepAwakeToggle)`, add:

```swift

        // Force the island open whenever ANY session is waiting for input, so a wait can't go
        // unnoticed while collapsed; auto-collapses again once resolved. On by default.
        let autoExpandToggle = NSMenuItem(title: "Auto-expand when waiting", action: #selector(toggleAutoExpandOnWaiting), keyEquivalent: "")
        autoExpandToggle.target = self; autoExpandToggle.isEnabled = true
        autoExpandToggle.state = autoExpandOnWaitingEnabled() ? .on : .off
        menu.addItem(autoExpandToggle)
```

- [ ] **Step 4: Wire `refresh()` to call `island.updateAutoExpand(...)`**

In `Sources/AgentIslandApp/main.swift`, find:

```swift
        let waiting = sessions.filter { isWaiting($0.status) }.count
```

Immediately after it, add:

```swift
        island.updateAutoExpand(anyWaiting: waiting > 0, enabled: islandEnabled && autoExpandOnWaitingEnabled())
```

- [ ] **Step 5: Build**

Run: `swift build 2>&1 | tail -20`

Expected: `Build complete!` with no errors.

- [ ] **Step 6: Commit**

```bash
git add Sources/AgentIslandApp/main.swift
git commit -m "feat(island): add auto-expand-on-waiting setting + menu toggle

Co-Authored-By: Claude Fable 5 <noreply@anthropic.com>"
```

---

## Task 4: Full test run + by-eye verification

**Files:** none (verification only)

- [ ] **Step 1: Run the full self-test suite**

Run: `swift run AgentIslandSelfTest 2>&1 | tail -5`

Expected: `ALL PASS — 508 checks`

- [ ] **Step 2: Launch the app and confirm the menu item**

Run: `swift run AgentIslandApp &`

Open the menu-bar item's menu. Confirm a checked "Auto-expand when waiting" item appears directly below "Keep Mac awake", and that clicking it toggles its checkmark (and persists across a `killall AgentIslandApp && swift run AgentIslandApp &` relaunch).

- [ ] **Step 3: By-eye — auto-expand fires and auto-collapses**

With the island collapsed and "Auto-expand when waiting" ON, get a real session (Claude/OpenCode/whatever is installed) into a waiting-for-input state (e.g. run a command that asks a permission question, or just wait for a turn to end). Confirm: the island auto-expands within one refresh tick (~3s) of the session going into `.waitingForInput`. Once you resolve the session (respond to it, or let it finish), confirm the island auto-collapses back down within ~3s — and that toggling "Show floating island" off and back on, or relaunching the app, still shows it collapsed (i.e. the auto-expand never wrote to the persisted `islandExpanded` default).

- [ ] **Step 4: By-eye — manual collapse during an active wait sticks**

While a session is still waiting and the island is auto-expanded, click the header to collapse it. Confirm it collapses and STAYS collapsed (does not pop back open on the next ~3s tick) for as long as that session (or any other) keeps waiting. Then resolve all waiting sessions and trigger a fresh wait (a different session, or the same one again after it goes idle and restarts) — confirm auto-expand fires again for the new episode.

- [ ] **Step 5: By-eye — setting off means no auto-expand**

Toggle "Auto-expand when waiting" off. Collapse the island manually. Get a session into a waiting state. Confirm the island does NOT auto-expand. Toggle the setting back on — confirm the very next waiting session does auto-expand it again.

- [ ] **Step 6: Final commit (if any fixups were needed during by-eye verification)**

If Steps 2-5 required any code changes, stage and commit them with a descriptive message following the same `Co-Authored-By` trailer as the earlier commits in this plan. If no changes were needed, there is nothing to commit for this task.
