import Foundation

/// Pure (no-FS) state + digest derivation for a Codex session, from its parsed rollout records plus
/// the file's mtime recency. Kept separate from the thin file scan (`CodexProvider`) so the crux
/// logic is exhaustively self-testable from fixtures, never touching a live `~/.codex`.
///
/// Codex has no hook/event mechanism we use, so state is inferred POLL-style, aligned with the
/// Claude semantics (`StateEngine` + the idle downgrade) via the same shape `OpenCodeState` uses:
///   - A turn in flight (last signal is `task_started`, a user message, a tool call, or a tool
///     output) ⇒ WORKING. A trailing tool call with no output is the Codex analogue of Claude's
///     trailing `tool_use` block.
///   - A turn that ENDED (`task_complete`, or `turn_aborted` = the user interrupted) ⇒ the agent
///     handed control back: recent ⇒ a brief lull still reads WORKING; then WAITING(stoppedTurn) —
///     "complete" is NOT `finished`; a stopped turn is waiting until the session goes idle, exactly
///     like every Claude row (`Models.swift`).
///   - Assistant text last with no turn-end event ⇒ the `StateEngine` text-tail rule: working within
///     the recency window, else waiting.
///   - EVERY state downgrades to finished/idle once quiet past the idle window — the OpenCode shape,
///     not the Claude waiting-only guard: a session dead (or blocked on an approval we can't see)
///     mid-tool-call must never pin the island to "working" (that defeats keep-awake — the exact
///     HIGH-severity bug the OpenCode review caught).
///
/// Never emits `.waitingForInput(.permission)` or `.finished(.failed)`: no approval/failure event
/// was observed in the verified sample (codex 0.144.1), and unverified parsing doesn't ship. If a
/// future spike captures a real approval-request record, classify it in `CodexRecord` and map it
/// here — that's the whole seam.
public enum CodexState {
    /// Recency window mirroring `StateEngine.workingRecencyWindow`: a file written this recently is
    /// treated as still live even if the tail momentarily looks stopped, smoothing the gap between a
    /// turn-end event and the next record landing (and covering a truncated mid-write tail line).
    public static let workingRecencyWindow: TimeInterval = 12
    /// A stopped/waiting session quiet longer than this reads as finished/idle, not "waiting on you"
    /// — the same downgrade the Claude polling path applies (`ClaudeCodeProvider.waitingIdleWindow`).
    public static let waitingIdleWindow: TimeInterval = 600

    /// Derive status from a session's records (chronological) + the rollout file's mtime.
    /// `lastActivity` plays the role the transcript mtime plays for Claude (one clock for discovery
    /// and state — codex appends a record for everything, so mtime is a faithful activity signal).
    public static func deriveStatus(records: [CodexRecord],
                                    lastActivity: Date?,
                                    now: Date = Date()) -> AgentStatus {
        // Quiet past the idle window ⇒ stale: no row may pin "working"/"waiting" forever. A missing
        // mtime is treated as stale (true), matching the discovery filter's conservative handling.
        let quietPastIdle = lastActivity.map { now.timeIntervalSince($0) > waitingIdleWindow } ?? true

        // Walk back to the last STATE-SIGNAL record — real files end on token_count / reasoning /
        // developer records after the terminal event; skipping them lets the turn outcome win.
        guard let last = records.last(where: \.isStateSignal) else {
            // No usable signal yet (only meta/noise) — spinning up ⇒ working, unless stale.
            return quietPastIdle ? .finished(.success) : .working
        }

        switch last.kind {
        case .taskComplete, .turnAborted, .assistantMessage:
            // The turn ended (completed, interrupted — any reason — or trailed off on assistant
            // text). Recent ⇒ brief lull, still working; quiet past idle ⇒ finished; else the ball
            // is in the user's court.
            let recent = lastActivity.map { now.timeIntervalSince($0) < workingRecencyWindow } ?? false
            if recent { return .working }
            if quietPastIdle { return .finished(.success) }
            return .waitingForInput(.stoppedTurn)

        case .taskStarted, .userMessage, .userItem, .toolCall, .toolOutput:
            // Turn in flight (agent processing / mid tool-loop) ⇒ working, unless it went cold —
            // a dead or approval-blocked session must not read as working forever.
            return quietPastIdle ? .finished(.success) : .working

        case .sessionMeta, .tokenCount, .other:
            // Unreachable (filtered by isStateSignal); conservative fallback.
            return quietPastIdle ? .finished(.success) : .working
        }
    }

    /// The session token figure: peak request context + total output — the same semantics as the
    /// Claude digest (peak `input + cache` plus deduped outputs). Codex's `token_count` events carry
    /// both ready-made: `last_token_usage.input_tokens` is that request's full context (cache
    /// included) and `total_token_usage.output_tokens` is codex's own cumulative output sum (take
    /// the latest, don't re-sum). Explicitly NOT `total_token_usage.input_tokens` — that re-counts
    /// the context every request (verified 2.5M on a ~100K-context session), the exact over-count
    /// the Claude token fix removed. 0 when no `token_count` was recorded.
    public static func tokens(records: [CodexRecord]) -> Int {
        var peakContext = 0, latestOutput = 0
        for r in records where r.kind == .tokenCount {
            if let c = r.lastRequestContext { peakContext = max(peakContext, c) }
            if let o = r.totalOutputTokens { latestOutput = o }
        }
        return peakContext + latestOutput
    }

    /// Step count = tool calls, the one-to-one analogue of the Claude digest's `tool_use` count.
    public static func steps(records: [CodexRecord]) -> Int {
        records.filter { $0.kind == .toolCall }.count
    }

    /// Conversation title: the first real user prompt (`event_msg/user_message`), trimmed; nil when
    /// blank — the renderer's sanitizer handles truncation. Mirrors the Claude digest's first-user-
    /// message title rule.
    public static func title(records: [CodexRecord]) -> String? {
        for r in records where r.kind == .userMessage {
            let t = (r.userText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { return t }
        }
        return nil
    }
}
