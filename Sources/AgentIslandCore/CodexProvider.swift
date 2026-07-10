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
///     ago but still being appended to). The per-file mtime check stays the single source of truth
///     for "active" — the date pruning only bounds how many DIRECTORIES a poll lists, and is a
///     heuristic trade-off (bounded walk cost vs. a session started further back than the slack),
///     not an exact filter.
///   - Sub-agent rollouts are their own files (`thread_source == "subagent"`) — excluded from
///     top-level rows, like OpenCode's `parent_id` sub-sessions (5 of 9 real files in the verified
///     sample were sub-agents of ONE parent; without this filter one session shows as six rows).
///     `parent_thread_id` in the meta is the seam for a future `subDigests` rollup.
///   - A resumed session can span multiple rollout files: rows are deduped by the session_meta id
///     (also used as the row's `fullID`, so identity — and downstream app state keyed by it, like
///     dismissed-finished or sound-cue history — survives a resume regardless of which physical file
///     currently wins), keeping the most recently written file's content. Never deduped by cwd —
///     parallel sessions in one repo are legitimately separate rows (exactly as Claude shows them).
///   - Rollout files are append-only and can grow to many MB over a long session; re-reading the
///     WHOLE file from byte 0 on every poll would scale the cost of a refresh tick with total
///     session size, forever, for as long as the session runs. `TailCache` reads only the bytes
///     appended since the last poll (or skips the read entirely when a file is untouched), so a
///     poll's cost scales with what changed since last time, not with the file's total size.
public struct CodexProvider: SessionProvider {
    public let kind: SessionProviderKind = .codex

    /// A session touched within this window is "active" — the shared recency filter, aliased
    /// (not merely mirrored) to the Claude poll path so the island's "active" definition can't
    /// silently diverge per provider if this constant is ever retuned.
    public static let activeWindow: TimeInterval = ClaudeCodeProvider.activeWindow
    /// Date-dir pruning slack: a rollout file sits in the date dir of its session START (local
    /// time) but stays active while appended to, so descend into dirs up to this much older than
    /// the cutoff. A heuristic bound trading a bit of extra (cheap) directory listing for coverage
    /// of long-lived resumed sessions — 90 days covers essentially every real resume pattern while
    /// still keeping the walk to at most a few dozen extra directory listings (never a file content
    /// read; that only happens for files whose mtime is within `activeWindow`).
    private static let datePruneSlack: TimeInterval = 90 * 86400

    private let sessionsDir: String
    private let fm = FileManager.default
    private let cache = TailCache()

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
                        guard let attrs = try? fm.attributesOfItem(atPath: p),
                              let mtime = attrs[.modificationDate] as? Date else { continue }
                        guard mtime >= cutoff else { continue }
                        let size = (attrs[.size] as? Int) ?? 0
                        let records = cache.records(atPath: p, mtime: mtime, size: size)
                        let fullID = Self.fileID(fromName: entry)
                        guard let session = Self.session(records: records, fullID: fullID,
                                                         mtime: mtime, now: now) else { continue }
                        // Dedup key = the emitted session's own fullID, which IS the session_meta
                        // id whenever one was parsed (see `session(...)`) — the same key across all
                        // rollout files belonging to one resumed conversation, independent of which
                        // file's fullID happened to win.
                        let key = session.fullID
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
    /// `fullID` is a FALLBACK identity (the file-derived id) used only when the session_meta record
    /// has no `id`/`session_id` of its own — the emitted row prefers the meta id, which is the same
    /// across every rollout file belonging to one resumed session.
    public static func session(records: [CodexRecord], fullID: String, mtime: Date,
                               now: Date = Date()) -> ProviderSession? {
        guard let meta = records.first(where: { $0.kind == .sessionMeta }) else { return nil }
        guard !meta.metaIsSubagent else { return nil }

        let id = meta.metaID ?? fullID
        let status = CodexState.deriveStatus(records: records, lastActivity: mtime, now: now)
        let dirName = ((meta.metaCwd ?? "") as NSString).lastPathComponent
        let label = !dirName.isEmpty ? dirName : String(id.prefix(8))
        return ProviderSession(provider: .codex, fullID: id, label: label,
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
}

/// Per-file incremental read cache, keyed by absolute path. Rollout files are append-only and can
/// grow to many MB over a long session; without this, every poll would re-read + re-JSON-parse the
/// ENTIRE file from byte 0, for as long as the session runs — a confirmed main-thread stutter risk
/// on long/heavy sessions (the daemon-fresh merge path runs this on a 3s main-thread timer). A file
/// whose mtime AND size are unchanged needs no I/O at all; a file that only grew is read from the
/// last committed byte offset, not from the start, so cost scales with what changed since the last
/// poll, not with the file's total size. Reference type: the (value-type) `CodexProvider` holds one
/// instance, shared across its repeated `poll()` calls — a fresh provider (as tests construct) is a
/// cold cache, never touching another instance's state.
private final class TailCache {
    fileprivate struct Entry {
        var mtime: Date
        var size: Int
        var records: [CodexRecord]      // every record committed so far, in file order
        var committedBytes: Int         // byte offset up to the end of the last committed line
    }
    private var entries: [String: Entry] = [:]

    /// Records for one rollout file, reusing what was already parsed when possible.
    func records(atPath path: String, mtime: Date, size: Int) -> [CodexRecord] {
        if let cached = entries[path], cached.mtime == mtime, cached.size == size {
            return cached.records   // untouched since the last poll — no I/O, no re-parse
        }
        // A file that shrank (rotated/rewritten — not expected for an append-only rollout log, but
        // handled defensively) can't be read incrementally from a now-invalid offset: start clean.
        let priorEntry = entries[path]
        let startFromScratch = priorEntry == nil || size < priorEntry!.size
        let priorRecords = startFromScratch ? [] : priorEntry!.records
        let priorOffset = startFromScratch ? 0 : priorEntry!.committedBytes

        guard let fh = FileHandle(forReadingAtPath: path) else { return priorRecords }
        defer { try? fh.close() }
        fh.seek(toFileOffset: UInt64(priorOffset))
        let chunk = fh.readDataToEndOfFile()
        guard !chunk.isEmpty else { return priorRecords }
        guard let text = String(data: chunk, encoding: .utf8) else {
            // A non-UTF8 chunk (e.g. a byte split mid multibyte character while codex is still
            // writing) — don't guess at a byte offset that might not round-trip cleanly next time;
            // drop the cache for this file and retry cleanly (from scratch) on the next poll rather
            // than risk a corrupted incremental offset silently misreading the file forever after.
            entries[path] = nil
            return priorRecords
        }
        guard let lastNewline = text.lastIndex(of: "\n") else {
            // The whole new chunk is one partial, still-being-written line — nothing new to commit
            // yet; don't advance the offset, so the next poll re-reads (and this time completes) it.
            return priorRecords
        }
        let committed = text[text.startIndex...lastNewline]
        let newRecords = committed.split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init).compactMap(CodexRecord.parse(line:))
        let allRecords = priorRecords + newRecords
        entries[path] = Entry(mtime: mtime, size: size, records: allRecords,
                              committedBytes: priorOffset + committed.utf8.count)
        return allRecords
    }
}
