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
///   - A click that COLLAPSES the panel while something is STILL waiting must stick — never
///     re-forced open again on the next refresh tick — regardless of whether the panel was open
///     via auto-expand or via the user's own earlier manual expand. It stays dismissed until the
///     waiting condition fully clears (a quiet moment), at which point a FUTURE wait can trigger
///     fresh.
public enum AutoExpandState: Equatable, Sendable {
    case idle
    case forced
    case dismissedThisEpisode

    /// What the state should become on this refresh tick.
    public static func next(current: AutoExpandState, anyWaiting: Bool, enabled: Bool,
                            manuallyExpanded: Bool) -> AutoExpandState {
        guard enabled, anyWaiting else { return .idle }
        if current == .dismissedThisEpisode { return .dismissedThisEpisode }
        if manuallyExpanded { return .idle }
        return .forced
    }

    /// What a header click should do. `anyWaiting` is the most recently observed waiting signal
    /// (from the last `next()` call) — a click can happen between refresh ticks, so this may be up
    /// to one tick stale, same as every other recency signal in this app.
    ///
    /// Returns the state AFTER the click, and whether the click should ALSO flip (and persist) the
    /// user's manual preference — false only when the click is purely dismissing an auto-expand-
    /// forced panel (so no "want expanded" preference gets persisted the user never asked for).
    public static func afterHeaderClick(current: AutoExpandState, anyWaiting: Bool,
                                        manuallyExpanded: Bool) -> (next: AutoExpandState, shouldToggleManual: Bool) {
        // The panel is open ONLY because auto-expand forced it (never manually expanded) — a click
        // just dismisses the force. Doesn't persist a preference the user didn't ask for.
        if current == .forced, !manuallyExpanded {
            return (.dismissedThisEpisode, false)
        }
        // Every other click is an ordinary manual toggle. If it's about to COLLAPSE the panel
        // (currently manually expanded) while something is STILL waiting, ALSO record the
        // dismissal — otherwise the very next tick sees the same wait still active and the panel
        // no longer manually expanded, and silently re-forces it back open, undoing the click.
        let isCollapsing = manuallyExpanded
        let next: AutoExpandState = (isCollapsing && anyWaiting) ? .dismissedThisEpisode : current
        return (next, true)
    }
}
