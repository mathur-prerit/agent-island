# Auto-expand island when waiting — design

## Context

The floating island panel (`IslandPanel`) has a manual collapsed/expanded state today
(`islandExpanded` in UserDefaults, toggled only by clicking the header). Nothing currently surfaces
a waiting session other than the collapsed one-line summary, the status-bar tooltip, and the pulse
animation — all of which require the user to already be looking at the menu bar. This feature makes
a waiting session impossible to miss: when any agent session enters `.waitingForInput`, the island
auto-expands to show it, and configurably so.

## Requirements (from brainstorm)

- New setting, **on by default**, toggle-able from the menu.
- When no session is waiting anymore, the island **auto-collapses back down** — a purely transient
  visual state that never touches the user's persisted `islandExpanded` preference.
- Must not fight a manual collapse click: dismissing an auto-expanded island must stick until the
  waiting condition fully clears, not re-trigger on the next 3s refresh tick.

## Setting

- `UserDefaults` bool key `islandAutoExpandOnWaiting`. Absent key reads as **on** (mirrors the
  `soundCueEnabled` "absent = default true" idiom, not the `keepAwakeKey` "absent = false" one,
  since the requirement is on-by-default).
- Menu: a checkbox item "Auto-expand when waiting", placed next to "Keep Mac awake" in
  `AppController.refresh()` — the existing cluster of standalone island-behavior toggles.
- `@objc private func toggleAutoExpandOnWaiting()` mirrors `toggleKeepAwake()` exactly: flip the
  UserDefaults bool, call `refresh()`.

## Trigger signal

`refresh()` already computes `waiting = sessions.filter { isWaiting($0.status) }.count` every 3s
tick (`main.swift:302`) — the same aggregation that drives today's tooltip and glyph pulse. No new
polling path; reuse this value directly as `anyWaiting = waiting > 0`.

## IslandPanel state model

Three properties, one persisted:

- `manualExpanded: Bool` — persisted under the existing `islandExpanded` key. Semantically identical
  to today's `expanded` property (renamed for clarity against the new transient state); changed and
  persisted ONLY by an actual manual header click.
- `autoExpandState: AutoExpandState` — transient (in-memory only), one of:
  - `.idle` — auto-expand isn't currently doing anything.
  - `.forced` — auto-expand is currently holding the panel open (this poll's `anyWaiting` is true,
    setting is on, and the user hasn't dismissed this episode).
  - `.dismissedThisEpisode` — the user clicked collapse while `.forced` was active; suppressed until
    `anyWaiting` next reads false (a clean break), at which point it resets to `.idle` and can
    trigger fresh on the next new wait.

Rendering/layout (`scrollView.isHidden`, `scrollHeight.constant`, header text) switches from reading
the old `expanded` stored property to a computed `isExpanded: Bool { manualExpanded || autoExpandState == .forced }`.

### `updateAutoExpand(anyWaiting: Bool, enabled: Bool)` — called every `refresh()` tick

```
guard enabled, anyWaiting else {
    autoExpandState = .idle   // condition cleared or feature off → auto-collapse (nothing forced anymore), ready to re-trigger next time
    render(); return
}
guard autoExpandState != .dismissedThisEpisode, !manualExpanded else { return }  // respect a dismissal or an already-open manual state
autoExpandState = .forced
render()
```

`enabled` passed in as `islandEnabled && autoExpandOnWaitingSetting` — a hidden island has nothing to
expand, so the floating-island toggle gates this too.

### `toggleCollapsed()` (header click) — updated

**Revised post-implementation** (an integration review found the original two-branch version below
let a manual collapse get silently re-forced open on the next tick — see "Integration fix" below).

```
let click = AutoExpandState.afterHeaderClick(current: autoExpandState, anyWaiting: lastAnyWaiting,
                                             manuallyExpanded: manualExpanded)
autoExpandState = click.next
if click.shouldToggleManual {
    manualExpanded.toggle()
    UserDefaults.standard.set(manualExpanded, forKey: Self.expandedKey)
}
render()
```

`afterHeaderClick` dismisses (records `.dismissedThisEpisode`, suppressing re-triggering until
`anyWaiting` next reads false) whenever the click either (a) dismisses a panel open ONLY because
auto-expand forced it, or (b) collapses a manually-expanded panel while something is STILL
waiting — both are "the user just told the panel to go away while an alert condition holds," and
both must stick the same way. `lastAnyWaiting` is a cache updated each `updateAutoExpand` tick
(`IslandPanel`'s `toggleCollapsed()` is a zero-argument `@objc` action, so it can't receive fresh
data at click time — the cache may be up to one refresh tick, ~3s, stale, same as everything else
in this app's polling cadence).

### Integration fix: manual-expand-overlapping-a-wait, then manual collapse mid-wait

The original design (directly above, now superseded) only recorded a dismissal when
`autoExpandState == .forced` at click time. But if the user manually expands the panel BEFORE any
wait starts, a session then starts waiting while it's already open (this correctly leaves
`autoExpandState == .idle` — nothing for auto-expand to force), and the user then manually
collapses it — that collapse doesn't touch `autoExpandState == .forced` at all, so no dismissal was
recorded, and the very next tick's `anyWaiting == true, manuallyExpanded == false` silently forced
it back open. Fixed by tracking `isCollapsing = manuallyExpanded` (this click is about to flip
`manuallyExpanded` from true to false) and recording the dismissal whenever `isCollapsing &&
anyWaiting`, not only in the auto-forced-only case.

## Explicitly out of scope (v1)

- No per-session retriggering during a `.dismissedThisEpisode` window — if a *different* session
  starts waiting while the current episode is still dismissed (no quiet gap), it does not re-expand.
  Only a full return to `anyWaiting == false` clears the dismissal. This matches "purely transient,
  doesn't fight you" over a more elaborate per-session snooze model.
- No animation/transition polish beyond whatever `render()`/`resizeAndReposition()` already do for a
  manual toggle — auto-expand reuses that same code path.

## Verification

- `swift build && swift run AgentIslandSelfTest` — add fixture-driven checks for `updateAutoExpand`
  (idle→forced on wait, forced→idle on clear, dismissed suppresses re-forcing while anyWaiting stays
  true, dismissed resets to idle once anyWaiting goes false) and for `toggleCollapsed`'s two branches
  (dismiss-a-forced-state vs. a normal manual toggle, including that dismissing never writes
  `islandExpanded`).
- By-eye: toggle "Auto-expand when waiting" on, make a session wait (or use a fixture session while
  testing) with the island collapsed → panel auto-expands; resolve the wait → auto-collapses back to
  whatever it was before; while auto-expanded, click the header → collapses and stays collapsed even
  though the session is still waiting; toggle the setting off → no auto-expand behavior at all.
