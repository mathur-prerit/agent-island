import Foundation

/// The Codex CLI session source, behind the `SessionProvider` protocol. Poll-only (no hook/event
/// mechanism assumed) — every refresh re-scans `~/.codex/sessions` READ-ONLY and maps recent
/// top-level rollout files into the shared model. Absent / unreadable / empty ⇒ no sessions.
///
/// Discovery mirrors `ClaudeCodeProvider`: files touched within `activeWindow` are "active", state
/// derives from parsed records + mtime recency (`CodexState`), and the sort is the shared
/// rank-then-recency rule. Codex-specific policy on top:
///   - Sessions live in DATE-PARTITIONED dirs (`YYYY/MM/DD/rollout-<local-ts>-<uuid>.jsonl`), so the
///     walk prunes date dirs older than the cutoff (with slack for a long-lived session started days
///     ago but still being appended to). The per-file mtime check stays the single source of truth.
///   - Sub-agent rollouts are their own files (`thread_source == "subagent"`) — excluded from
///     top-level rows, like OpenCode's `parent_id` sub-sessions (5 of 9 real files in the verified
///     sample were sub-agents of ONE parent; without this filter one session shows as six rows).
///     `parent_thread_id` in the meta is the seam for a future `subDigests` rollup.
///   - A resumed session can span multiple rollout files: rows are deduped by the session_meta id,
///     keeping the most recently written file. Never deduped by cwd — parallel sessions in one repo
///     are legitimately separate rows (exactly as Claude shows them).
public struct CodexProvider: SessionProvider {
    public let kind: SessionProviderKind = .codex

    /// A session touched within this window is "active" — the shared recency filter
    /// (`ClaudeCodeProvider.activeWindow`).
    public static let activeWindow: TimeInterval = 1800
    /// Date-dir pruning slack: a rollout file sits in the date dir of its session START (local
    /// time) but stays active while appended to, so descend into dirs up to this much older than
    /// the cutoff. Bounds the walk to ~a week of dirs, not all-time history.
    private static let datePruneSlack: TimeInterval = 7 * 86400

    private let sessionsDir: String
    private let fm = FileManager.default

    public init(sessionsDir: String = (("~/.codex/sessions") as NSString).expandingTildeInPath) {
        self.sessionsDir = sessionsDir
    }

    public func poll(now: Date) -> [ProviderSession] {
        let cutoff = now.addingTimeInterval(-Self.activeWindow)
        // Dir names are the session-start LOCAL date (they match the local timestamps in the
        // filenames), so prune against local-timezone GREGORIAN components — codex names the dirs
        // in Gregorian regardless of the user's locale calendar.
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = TimeZone.current
        let pc = gregorian.dateComponents([.year, .month, .day],
                                          from: cutoff.addingTimeInterval(-Self.datePruneSlack))
        let prune = (pc.year ?? 1970, pc.month ?? 1, pc.day ?? 1)

        // Dedup by session id across rollout files (resume case): newest mtime wins.
        var newest: [String: (session: ProviderSession, mtime: Date)] = [:]
        for (y, yPath) in numericSubdirs(sessionsDir) where (y, 12, 31) >= prune {
            for (m, mPath) in numericSubdirs(yPath) where (y, m, 31) >= prune {
                for (d, dPath) in numericSubdirs(mPath) where (y, m, d) >= prune {
                    guard let entries = try? fm.contentsOfDirectory(atPath: dPath) else { continue }
                    for entry in entries where entry.hasPrefix("rollout-") && entry.hasSuffix(".jsonl") {
                        let p = "\(dPath)/\(entry)"
                        let mtime = ((try? fm.attributesOfItem(atPath: p))?[.modificationDate] as? Date) ?? .distantPast
                        guard mtime >= cutoff else { continue }
                        let records = readLines(p).compactMap(CodexRecord.parse(line:))
                        let fullID = Self.fileID(fromName: entry)
                        guard let session = Self.session(records: records, fullID: fullID,
                                                         mtime: mtime, now: now) else { continue }
                        let key = records.first(where: { $0.kind == .sessionMeta })?.metaID ?? fullID
                        if let existing = newest[key], existing.mtime >= mtime { continue }
                        newest[key] = (session, mtime)
                    }
                }
            }
        }
        return newest.values.map(\.session).sorted {
            let ra = DisplayPriority.rank($0.status), rb = DisplayPriority.rank($1.status)
            if ra != rb { return ra < rb }
            return ($0.lastActivity ?? .distantPast) > ($1.lastActivity ?? .distantPast)
        }
    }

    /// PURE per-rollout mapping — no FS; unit-testable from fixture lines. Returns nil to OMIT the
    /// file: no parseable `session_meta` (identity/label anchor missing — a truncated-at-birth file
    /// reappears next poll once flushed; "parse uncertainty ⇒ omit, never crash"), or a sub-agent
    /// rollout (not a top-level row). A missing cwd only degrades the label, never drops a live row.
    public static func session(records: [CodexRecord], fullID: String, mtime: Date,
                               now: Date = Date()) -> ProviderSession? {
        guard let meta = records.first(where: { $0.kind == .sessionMeta }) else { return nil }
        guard !meta.metaIsSubagent else { return nil }

        let status = CodexState.deriveStatus(records: records, lastActivity: mtime, now: now)
        let dirName = ((meta.metaCwd ?? "") as NSString).lastPathComponent
        let label = !dirName.isEmpty ? dirName : String(fullID.prefix(8))
        return ProviderSession(provider: .codex, fullID: fullID, label: label,
                               title: CodexState.title(records: records),
                               status: status, tokens: CodexState.tokens(records: records),
                               startedAt: meta.metaStartedAt,
                               steps: CodexState.steps(records: records),
                               subDigests: [], lastActivity: mtime)
    }

    /// The stable per-file id: the trailing UUID of `rollout-<ts>-<uuid>.jsonl` (verified equal to
    /// the session_meta id). Falls back to the whole basename if the shape ever changes — never nil.
    public static func fileID(fromName name: String) -> String {
        let base = ((name as NSString).lastPathComponent as NSString).deletingPathExtension
        guard base.count > 36 else { return base }
        return String(base.suffix(36))
    }

    /// Numerically-named subdirectories (the `YYYY`/`MM`/`DD` levels), as (number, path). Junk
    /// entries are skipped, listing failures yield [] — same fail-soft shape as the Claude scan.
    private func numericSubdirs(_ path: String) -> [(Int, String)] {
        guard let entries = try? fm.contentsOfDirectory(atPath: path) else { return [] }
        var out: [(Int, String)] = []
        for entry in entries {
            guard let n = Int(entry) else { continue }
            let p = "\(path)/\(entry)"
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue else { continue }
            out.append((n, p))
        }
        return out
    }

    private func readLines(_ path: String) -> [String] {
        (try? String(contentsOfFile: path, encoding: .utf8))?
            .split(separator: "\n", omittingEmptySubsequences: true).map(String.init) ?? []
    }
}
