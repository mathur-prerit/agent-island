import Foundation

/// The slice of one Codex CLI rollout line that discovery/state/digest need. Codex stores sessions
/// as JSONL under `~/.codex/sessions/YYYY/MM/DD/rollout-<ts>-<uuid>.jsonl`, every line
/// `{"timestamp": ISO-8601, "type": ..., "payload": {...}}`. The interesting vocabulary is nested:
/// `event_msg` and `response_item` lines carry their real kind in `payload.type`. Verified read-only
/// against real codex 0.144.1 data — see `spike/FINDINGS.md`. Centralizing the parse here (one
/// adapter, mirroring `TranscriptAdapter`/`OpenCodeMessage`) keeps a format change to one
/// blast-radius point and makes it self-testable without a live `~/.codex`.
public struct CodexRecord: Equatable, Sendable {
    /// The flattened record vocabulary state derivation works over. Unknown top-level or payload
    /// types map to `.other` (a record, NOT a parse failure) so future codex versions degrade to
    /// "ignored noise", never to a crash or a bogus state signal.
    public enum Kind: Equatable, Sendable {
        case sessionMeta        // session_meta — identity/label anchor (first line of a rollout)
        case taskStarted        // event_msg/task_started — a turn began
        case taskComplete       // event_msg/task_complete — the turn ended, agent handed back
        case turnAborted        // event_msg/turn_aborted — the user interrupted (any reason)
        case tokenCount         // event_msg/token_count — usage snapshot (NOT a state signal)
        case userMessage        // event_msg/user_message — the human's actual prompt text
        case assistantMessage   // assistant text: response_item message(assistant) / agent_message
        case userItem           // response_item/message role=user (transcript-side user record)
        case toolCall           // response_item/{custom_tool_call,function_call}
        case toolOutput         // response_item/{custom_tool_call_output,function_call_output}
        case other              // developer messages, reasoning, world_state, unknown types, …
    }

    public let kind: Kind
    // session_meta slice
    public let metaID: String?              // payload.id (verified == the filename's uuid)
    public let metaStartedAt: Date?         // payload.timestamp (session start)
    public let metaCwd: String?             // payload.cwd
    public let metaIsSubagent: Bool         // payload.thread_source == "subagent" (own rollout file)
    // event_msg/user_message slice
    public let userText: String?            // payload.message
    // event_msg/token_count slice
    public let lastRequestContext: Int?     // payload.info.last_token_usage.input_tokens
    public let totalOutputTokens: Int?      // payload.info.total_token_usage.output_tokens

    public init(kind: Kind, metaID: String? = nil, metaStartedAt: Date? = nil, metaCwd: String? = nil,
                metaIsSubagent: Bool = false, userText: String? = nil,
                lastRequestContext: Int? = nil, totalOutputTokens: Int? = nil) {
        self.kind = kind
        self.metaID = metaID
        self.metaStartedAt = metaStartedAt
        self.metaCwd = metaCwd
        self.metaIsSubagent = metaIsSubagent
        self.userText = userText
        self.lastRequestContext = lastRequestContext
        self.totalOutputTokens = totalOutputTokens
    }

    /// Whether this record moves the conversation (and so may decide the session's state). The
    /// skip-list matters: real rollout files end on `token_count`/`reasoning`/developer records
    /// AFTER the terminal event — walking past them is what lets the actual turn outcome win.
    public var isStateSignal: Bool {
        switch kind {
        case .taskStarted, .taskComplete, .turnAborted,
             .userMessage, .userItem, .assistantMessage, .toolCall, .toolOutput:
            return true
        case .sessionMeta, .tokenCount, .other:
            return false
        }
    }

    /// Parse one rollout JSONL line. Returns nil for blank/unparseable input or a line with no
    /// top-level `type` — the caller treats file tails leniently (a truncated mid-write last line is
    /// skipped, never crashes), exactly like `TranscriptAdapter.parseLine`.
    public static func parse(line: String) -> CodexRecord? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let bytes = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              let type = obj["type"] as? String
        else { return nil }

        let payload = obj["payload"] as? [String: Any] ?? [:]

        switch type {
        case "session_meta":
            // `thread_source` is the verified subagent marker; a dict-shaped `source` carrying a
            // `subagent` key is the same fact from the other end — accept either (belt-and-suspenders
            // against either field drifting). The `subagent` value must itself be a populated dict —
            // an explicit JSON null there (`"source":{"subagent":null}`) is NOT "present" and must not
            // misclassify a top-level session as a sub-agent (NSNull != nil, so a naive `!= nil` check
            // would trip on it and silently drop a real top-level row).
            let threadSource = payload["thread_source"] as? String
            let sourceDict = payload["source"] as? [String: Any]
            let isSub = threadSource == "subagent" || (sourceDict?["subagent"] as? [String: Any]) != nil
            let ts = (payload["timestamp"] as? String) ?? (obj["timestamp"] as? String)
            return CodexRecord(kind: .sessionMeta,
                               metaID: payload["id"] as? String ?? payload["session_id"] as? String,
                               metaStartedAt: ts.flatMap(TranscriptClock.parse),
                               metaCwd: payload["cwd"] as? String,
                               metaIsSubagent: isSub)

        case "event_msg":
            switch payload["type"] as? String {
            case "task_started":  return CodexRecord(kind: .taskStarted)
            case "task_complete": return CodexRecord(kind: .taskComplete)
            case "turn_aborted":  return CodexRecord(kind: .turnAborted)
            case "agent_message": return CodexRecord(kind: .assistantMessage)
            case "user_message":
                return CodexRecord(kind: .userMessage, userText: payload["message"] as? String)
            case "token_count":
                let info = payload["info"] as? [String: Any]
                let lastUsage = info?["last_token_usage"] as? [String: Any]
                let totalUsage = info?["total_token_usage"] as? [String: Any]
                return CodexRecord(kind: .tokenCount,
                                   lastRequestContext: intValue(lastUsage?["input_tokens"]),
                                   totalOutputTokens: intValue(totalUsage?["output_tokens"]))
            default:              return CodexRecord(kind: .other)
            }

        case "response_item":
            switch payload["type"] as? String {
            case "message":
                switch payload["role"] as? String {
                case "assistant": return CodexRecord(kind: .assistantMessage)
                case "user":      return CodexRecord(kind: .userItem)
                // "developer" is INJECTED instructions (permissions/AGENTS.md), not the human —
                // treating it as conversation would fake activity.
                default:          return CodexRecord(kind: .other)
                }
            case "agent_message":                          return CodexRecord(kind: .assistantMessage)
            case "custom_tool_call", "function_call":      return CodexRecord(kind: .toolCall)
            case "custom_tool_call_output", "function_call_output":
                return CodexRecord(kind: .toolOutput)
            default:                                       return CodexRecord(kind: .other)
            }

        default:
            return CodexRecord(kind: .other)
        }
    }

    /// Coerce a JSON number (Int or Double) to Int; nil for anything else. Token counts can round-
    /// trip as Double — a plain `as? Int` cast would silently drop them (same as `OpenCodeMessage`).
    /// Clamped, never trapping: `Int(d)` on a Double outside `Int`'s range (or non-finite) is a
    /// FATAL runtime trap in Swift, not a normal failure — an absent-day-1 fuzz test reproduced a
    /// full app crash from a single oversized/garbled `token_count` value, which violates this
    /// provider's fail-soft contract (garbage input must never crash, only omit/degrade).
    private static func intValue(_ any: Any?) -> Int? {
        if let i = any as? Int { return i }
        if let d = any as? Double {
            guard d.isFinite else { return nil }
            if d >= Double(Int.max) { return Int.max }
            if d <= Double(Int.min) { return Int.min }
            return Int(d)
        }
        return nil
    }
}
