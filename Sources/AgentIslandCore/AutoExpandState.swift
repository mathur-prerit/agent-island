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
        guard enabled, anyWaiting else { return .idle }
        if current == .dismissedThisEpisode { return .dismissedThisEpisode }
        if manuallyExpanded { return .idle }
        return .forced
    }

    /// What a header click should do while in this state. Returns the state AFTER the click, and
    /// whether the click should ALSO flip (and persist) the user's manual preference.
    public static func afterHeaderClick(current: AutoExpandState,
                                        manuallyExpanded: Bool) -> (next: AutoExpandState, shouldToggleManual: Bool) {
        if current == .forced, !manuallyExpanded {
            return (.dismissedThisEpisode, false)
        }
        return (current, true)
    }
}
