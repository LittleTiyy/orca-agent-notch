import AppKit
import ApplicationServices
import Darwin
import SQLite3

// MARK: - Model

enum AgentKind: String, CaseIterable {
    case antigravity = "AGY"
    case grok = "Grok"
    case codex = "Codex"
    case claude = "Claude Code"
    case opencode = "OpenCode"
}

struct SessionJumpTarget: Equatable {
    let isOrca: Bool
    let kind: AgentKind
    let orcaSessionID: String
    let orcaWorkspaceID: String
    let orcaBotName: String
}

struct AgentSession {
    let id: String
    let kind: AgentKind
    let title: String
    let snippet: String
    let model: String
    let lastModified: Date
    var prompt: String = ""
    var threadID: String = ""
    var parentID: String?
    var nickname: String?
    var children: [AgentSession] = []
    var isLive: Bool = false  // process alive (from discovery, never mtime)
    // Exact busy & needs-attention flags when backed by Orca's SQLite state
    var orcaBusy: Bool? = nil
    var needsAttention: Bool = false
    var isOrca: Bool = false
    var orcaSessionID: String = ""
    var orcaWorkspaceID: String = ""
    var orcaBotName: String = ""
    // last user/assistant entry — housekeeping writes (away_summary etc.)
    // bump the file mtime but must not count as activity
    var lastActivity: Date?
    var jumpTarget: SessionJumpTarget {
        SessionJumpTarget(
            isOrca: isOrca,
            kind: kind,
            orcaSessionID: orcaSessionID,
            orcaWorkspaceID: orcaWorkspaceID,
            orcaBotName: orcaBotName
        )
    }
    // hybrid: Orca gives exact turn state; terminal falls back to alive + recent write
    var isBusy: Bool {
        if let exact = orcaBusy { return isLive && exact }
        return isLive && Date().timeIntervalSince(lastActivity ?? lastModified) < 30
    }
    var anyLive: Bool { isLive || children.contains { $0.isLive } }
    var anyBusy: Bool { isBusy || children.contains { $0.isBusy } }
    var anyAttention: Bool { needsAttention || children.contains { $0.needsAttention } }
    var effectiveLastModified: Date { children.reduce(lastModified) { max($0, $1.lastModified) } }
}

// MARK: - Process discovery
// Ported from open-vibe-island's ActiveAgentProcessDiscovery: "a session IS a
// running agent process in a terminal." `ps` finds agent processes (a TTY is
// required, which excludes headless/background sessions), `lsof` maps each
// process to the transcript file it holds open. Liveness comes from the OS,
// never from transcript mtimes.

final class ProcessDiscovery {
    // Claude Code appends-and-closes its transcript, so lsof usually shows no
    // open jsonl for it — open-vibe-island falls back to the process cwd (and
    // claims by tty so a terminal maps to one session). Codex holds its
    // rollout file open, so the path route always works there.
    struct Snapshot { let kind: AgentKind; let transcriptPath: String?; let cwd: String? }

    // open-vibe-island uses 0.5s/0.2s here, but Process-spawn overhead under
    // heavy load (a codex swarm compiling) blows through 0.2s and every agent
    // reads as dead — so: generous budgets, and ONE batched lsof per poll.
    private static let psTimeout: TimeInterval = 2.0
    private static let lsofTimeout: TimeInterval = 2.0

    func liveTranscripts() -> [Snapshot] {
        guard let psOut = run("/bin/ps", ["-Ao", "pid=,ppid=,tty=,command="], timeout: Self.psTimeout) else { return [] }
        var candidates: [(pid: String, tty: String, kind: AgentKind)] = []
        var foundOpenCode = false
        for line in psOut.split(whereSeparator: \.isNewline) {
            let parts = line.trimmingCharacters(in: .whitespacesAndNewlines)
                .split(maxSplits: 3, whereSeparator: \.isWhitespace)
            guard parts.count == 4 else { continue }
            let pid = String(parts[0]), tty = String(parts[2])
            let command = String(parts[3]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !command.isEmpty else { continue }
            if isOpenCode(command) {
                foundOpenCode = true
                continue
            }
            guard tty != "??" else { continue }  // terminal-attached check for Claude/Codex
            if isClaude(command) { candidates.append((pid, tty, .claude)) }
            else if isCodex(command) { candidates.append((pid, tty, .codex)) }
        }
        let chunks = lsofChunks(pids: candidates.map(\.pid))
        var out: [Snapshot] = []
        var claimed = Set<String>()
        for (pid, tty, kind) in candidates {
            guard let lsof = chunks[pid] else { continue }
            let cwd = workingDirectory(from: lsof)
            // Claude subagents run in .claude/worktrees/agent-*/ — they are
            // metadata on the parent session, not sessions of their own.
            if kind == .claude, let cwd, cwd.contains("/.claude/worktrees/agent-") { continue }
            switch kind {
            case .claude:
                let path = bestClaudeTranscript(in: lsof, cwd: cwd)
                guard path != nil || cwd != nil else { continue }
                // claim key: sessionID ?? tty ?? cwd — one session per terminal
                guard claimed.insert("claude:\(path ?? tty)").inserted else { continue }
                out.append(Snapshot(kind: kind, transcriptPath: path, cwd: cwd))
            case .codex:
                guard let path = bestCodexTranscript(in: lsof),
                      claimed.insert("codex:\(path)").inserted else { continue }
                out.append(Snapshot(kind: kind, transcriptPath: path, cwd: cwd))
            case .antigravity, .grok, .opencode:
                break
            }
        }
        if foundOpenCode {
            out.append(Snapshot(kind: .opencode, transcriptPath: nil, cwd: nil))
        }
        return out
    }

    /// One lsof for all pids; -Fn output is split per-pid on its `p<pid>` markers.
    private func lsofChunks(pids: [String]) -> [String: String] {
        guard !pids.isEmpty,
              let outText = run("/usr/sbin/lsof", ["-a", "-p", pids.joined(separator: ","), "-Fn"], timeout: Self.lsofTimeout) else { return [:] }
        var chunks: [String: String] = [:]
        var curPid: String?
        var cur = ""
        for line in outText.split(whereSeparator: \.isNewline) {
            if line.first == "p" {
                if let p = curPid { chunks[p] = cur }
                curPid = String(line.dropFirst())
                cur = ""
            } else {
                cur += line + "\n"
            }
        }
        if let p = curPid { chunks[p] = cur }
        return chunks
    }

    func isClaude(_ command: String) -> Bool {
        let lowered = command.lowercased()
        if lowered.contains("/.local/bin/claude") { return true }
        guard let first = lowered.split(separator: " ").first.map(String.init) else { return false }
        return first == "claude" || first.hasSuffix("/claude")
    }

    func isCodex(_ command: String) -> Bool {
        let lowered = command.lowercased()
        guard let first = lowered.split(separator: " ").first.map(String.init) else { return false }
        return first == "codex" || first.hasSuffix("/codex") || lowered.contains("/codex/codex")
    }

    func isOpenCode(_ command: String) -> Bool {
        let lowered = command.lowercased()
        guard let first = lowered.split(separator: " ").first.map(String.init) else { return false }
        return first == "opencode" || first.hasSuffix("/opencode") || lowered.contains("/.opencode/bin/opencode")
    }

    func workingDirectory(from lsof: String) -> String? {
        let lines = lsof.split(whereSeparator: \.isNewline).map(String.init)
        for i in lines.indices where lines[i] == "fcwd" && lines.indices.contains(i + 1) {
            let next = lines[i + 1]
            guard next.first == "n" else { continue }
            let v = String(next.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
            if v.hasPrefix("/") { return v }
        }
        return nil
    }

    private func paths(in lsof: String, containing fragment: String) -> [String] {
        lsof.split(whereSeparator: \.isNewline).compactMap {
            guard $0.first == "n" else { return nil }
            let v = String($0.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
            return v.contains(fragment) && v.hasSuffix(".jsonl") ? v : nil
        }
    }

    func bestClaudeTranscript(in lsof: String, cwd: String?) -> String? {
        let all = paths(in: lsof, containing: "/.claude/projects/")
        // a claude process can hold several project transcripts open; prefer
        // the one whose encoded project dir matches the process cwd
        if all.count > 1, let cwd {
            let encoded = cwd.replacingOccurrences(of: "/", with: "-")
            if let preferred = all.first(where: { $0.contains(encoded) }) { return preferred }
        }
        return all.first
    }

    func bestCodexTranscript(in lsof: String) -> String? {
        // rollout filenames embed a timestamp, so the max name is the newest
        paths(in: lsof, containing: "/.codex/sessions/").max {
            URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent
                < URL(fileURLWithPath: $1).deletingPathExtension().lastPathComponent
        }
    }

    func run(_ path: String, _ args: [String], timeout: TimeInterval) -> String? {
        autoreleasepool {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = args
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            p.standardInput = FileHandle.nullDevice
            defer {
                try? pipe.fileHandleForReading.close()
                try? pipe.fileHandleForWriting.close()
            }
            do { try p.run() } catch { return nil }
            try? pipe.fileHandleForWriting.close()

            let pid = p.processIdentifier
            let readFD = pipe.fileHandleForReading.fileDescriptor
            let flags = fcntl(readFD, F_GETFL)
            if flags >= 0 {
                _ = fcntl(readFD, F_SETFL, flags | O_NONBLOCK)
            }

            let timeoutNs = UInt64(max(0.0, timeout) * 1_000_000_000.0)
            let deadline = DispatchTime.now().uptimeNanoseconds &+ timeoutNs
            var data = Data()
            var buf = [UInt8](repeating: 0, count: 16_384)
            var reachedEOF = false
            var timedOut = false

            while !reachedEOF {
                let nowNs = DispatchTime.now().uptimeNanoseconds
                if nowNs >= deadline {
                    timedOut = true
                    break
                }
                let remainingMs = Int32(min(Int64(50), max(Int64(1), Int64((deadline - nowNs) / 1_000_000))))
                var pfd = pollfd(fd: readFD, events: Int16(POLLIN | POLLHUP), revents: 0)
                let rc = Darwin.poll(&pfd, 1, remainingMs)
                if rc < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if rc == 0 {
                    continue
                }
                while true {
                    let n = Darwin.read(readFD, &buf, buf.count)
                    if n > 0 {
                        data.append(contentsOf: buf[0..<n])
                    } else if n == 0 {
                        reachedEOF = true
                        break
                    } else if errno == EINTR {
                        continue
                    } else if errno == EAGAIN || errno == EWOULDBLOCK {
                        break
                    } else {
                        reachedEOF = true
                        break
                    }
                }
            }

            func waitForChild(maxMs: Int64) -> Bool {
                let waitDeadline = DispatchTime.now().uptimeNanoseconds &+ UInt64(max(0, maxMs)) * 1_000_000
                var status: Int32 = 0
                while true {
                    let r = waitpid(pid, &status, WNOHANG)
                    if r == pid || (r < 0 && errno == ECHILD) { return true }
                    if r < 0 && errno != EINTR { return true }
                    if DispatchTime.now().uptimeNanoseconds >= waitDeadline { return false }
                    usleep(5_000)
                }
            }

            if timedOut {
                kill(pid, SIGTERM)
                if !waitForChild(maxMs: 80) {
                    kill(pid, SIGKILL)
                    var status: Int32 = 0
                    _ = waitpid(pid, &status, 0)
                }
                return nil
            }

            if !waitForChild(maxMs: 200) {
                kill(pid, SIGKILL)
                var status: Int32 = 0
                _ = waitpid(pid, &status, 0)
            }
            return String(data: data, encoding: .utf8)
        }
    }
}

// MARK: - Session scanning

final class SessionScanner {
    private let fm = FileManager.default
    private let home: URL
    private let orcaDBPathOverride: String?
    private let openCodeDBPathOverride: String?
    private let botItemsDBPathOverride: String?
    private let worktreeHistoryPathOverride: String?
    private let botsDirOverride: URL?
    private let botLookAroundPathOverride: String?

    init(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        orcaDBPath: String? = nil,
        openCodeDBPath: String? = nil,
        botItemsDBPath: String? = nil,
        worktreeHistoryPath: String? = nil,
        botsDir: URL? = nil,
        botLookAroundPath: String? = nil
    ) {
        self.home = home
        self.orcaDBPathOverride = orcaDBPath
        self.openCodeDBPathOverride = openCodeDBPath
        self.botItemsDBPathOverride = botItemsDBPath
        self.worktreeHistoryPathOverride = worktreeHistoryPath
        self.botsDirOverride = botsDir
        self.botLookAroundPathOverride = botLookAroundPath
    }

    /// `live` = transcript paths held open by a running agent process;
    /// `claudeCwdCounts` = encoded-project-dir → number of claude processes
    /// with that cwd (the fallback when claude exposes no open transcript).
    /// Together they are the sole source of truth for isRunning.
    func scan(live: Set<String>, claudeCwdCounts: [String: Int], openCodeAlive: Bool = false, now: Date = Date()) -> [AgentSession] {
        let recent: (AgentSession) -> Bool = { $0.isLive || now.timeIntervalSince($0.lastModified) < 6 * 3600 }
        let orcaSessions = scanOrca(now: now).filter(recent)
        let orcaNativeIDs = Set(orcaSessions.map(\.threadID).filter { !$0.isEmpty })
        let orcaCodexTimes = orcaSessions.filter { $0.kind == .codex }.map(\.lastModified)
        let terminalCodex = groupCodex(scanCodex(live: live, now: now).filter(recent)).filter { sess in
            if orcaNativeIDs.contains(sess.threadID) { return false }
            // Avoid showing duplicate Codex row when Orca already tracks the same session
            if orcaCodexTimes.contains(where: { abs($0.timeIntervalSince(sess.lastModified)) < 300 }) {
                return false
            }
            return true
        }
        let standaloneAgy = scanStandaloneAntigravity(excludingIDs: orcaNativeIDs, now: now).filter(recent)
        let openCodeSessions = scanOpenCode(processAlive: openCodeAlive, excludingIDs: orcaNativeIDs, now: now).filter(recent)
        let terminalClaude = scanClaude(live: live, cwdCounts: claudeCwdCounts, now: now).filter(recent)
        var sessions = orcaSessions + standaloneAgy + openCodeSessions + terminalClaude + terminalCodex
        sessions.sort {
            if $0.anyAttention != $1.anyAttention { return $0.anyAttention }
            if $0.anyBusy != $1.anyBusy { return $0.anyBusy }
            return $0.effectiveLastModified > $1.effectiveLastModified
        }
        return sessions
    }

    /// Scans standalone OpenCode sessions under ~/.local/share/opencode/opencode.db in read-only mode.
    func scanOpenCode(processAlive: Bool, excludingIDs: Set<String>, now: Date = Date()) -> [AgentSession] {
        let dbPath = openCodeDBPathOverride ?? home
            .appendingPathComponent(".local/share/opencode/opencode.db")
            .path
        guard fm.fileExists(atPath: dbPath) else { return [] }
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(dbPath, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return []
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 200)

        let sql = """
        SELECT
          s.id,
          COALESCE(s.directory, ''),
          COALESCE(s.title, ''),
          COALESCE(json_extract(s.model, '$.id'), ''),
          COALESCE((SELECT json_extract(m.data, '$.role') FROM message m WHERE m.session_id = s.id ORDER BY m.time_created DESC LIMIT 1), ''),
          (SELECT json_extract(m.data, '$.time.completed') FROM message m WHERE m.session_id = s.id ORDER BY m.time_created DESC LIMIT 1),
          COALESCE((SELECT json_extract(m.data, '$.finish') FROM message m WHERE m.session_id = s.id ORDER BY m.time_created DESC LIMIT 1), ''),
          COALESCE((SELECT json_extract(m.data, '$.modelID') FROM message m WHERE m.session_id = s.id ORDER BY m.time_created DESC LIMIT 1), ''),
          COALESCE((SELECT MAX(m.time_updated) FROM message m WHERE m.session_id = s.id), 0),
          COALESCE((SELECT MAX(p.time_updated) FROM part p WHERE p.session_id = s.id), 0),
          CASE WHEN EXISTS (
            SELECT 1 FROM part p
            WHERE p.session_id = s.id
              AND json_extract(p.data, '$.type') = 'tool'
              AND json_extract(p.data, '$.state.status') IN ('running', 'pending')
          ) THEN 1 ELSE 0 END,
          CASE WHEN EXISTS (
            SELECT 1 FROM part p
            WHERE p.session_id = s.id
              AND json_extract(p.data, '$.type') = 'tool'
              AND json_extract(p.data, '$.state.status') IN ('running', 'pending')
              AND lower(COALESCE(json_extract(p.data, '$.tool'), '')) IN ('question', 'ask_user_question', 'ask_question')
          ) THEN 1 ELSE 0 END,
          COALESCE((
            SELECT COALESCE(json_extract(p.data, '$.text'), '')
            FROM part p
            WHERE p.session_id = s.id
              AND json_extract(p.data, '$.type') = 'text'
              AND length(trim(COALESCE(json_extract(p.data, '$.text'), ''))) > 0
            ORDER BY p.time_updated DESC
            LIMIT 1
          ), '')
        FROM session s
        WHERE s.time_archived IS NULL AND s.parent_id IS NULL
        ORDER BY s.time_updated DESC
        LIMIT 15;
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }

        func colStr(_ idx: Int32) -> String {
            guard let ptr = sqlite3_column_text(stmt, idx) else { return "" }
            return String(cString: ptr)
        }

        var out: [AgentSession] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let sid = colStr(0)
            if excludingIDs.contains(sid) { continue }
            let dir = colStr(1)
            let rawTitle = colStr(2).trimmingCharacters(in: .whitespacesAndNewlines)
            let sessModel = colStr(3)
            let lastRole = colStr(4)
            let lastMsgCompletedIsNull = (sqlite3_column_type(stmt, 5) == SQLITE_NULL || sqlite3_column_int64(stmt, 5) == 0)
            let lastFinish = colStr(6)
            let msgModel = colStr(7)
            let lastMsgUpdated = sqlite3_column_int64(stmt, 8)
            let lastPartUpdated = sqlite3_column_int64(stmt, 9)
            let hasRunningTool = sqlite3_column_int(stmt, 10) == 1
            let needsDecision = sqlite3_column_int(stmt, 11) == 1
            let rawReply = colStr(12)

            let realTsMs = max(lastMsgUpdated, lastPartUpdated)
            if realTsMs == 0 { continue }

            let modified = Date(timeIntervalSince1970: TimeInterval(realTsMs) / 1000.0)
            let age = now.timeIntervalSince(modified)
            let openTurn = (lastRole == "assistant" && lastMsgCompletedIsNull)
                || hasRunningTool
                || (lastRole == "assistant" && lastFinish == "tool-calls" && age < 20)
                || (lastRole == "user" && age < 20)
            let isBusy = processAlive && openTurn && age < 300
            let isLive = processAlive && (isBusy || age < 180)

            let wsName = (dir as NSString).lastPathComponent
            let workspace = wsName.isEmpty ? "OpenCode" : wsName
            let sessionTitle = rawTitle.hasPrefix("New session - ") ? "" : rawTitle
            let model = !msgModel.isEmpty ? msgModel : (!sessModel.isEmpty ? sessModel : "OpenCode")
            let snippet = cleanMarkdownPreview(rawReply)

            var sess = AgentSession(
                id: "opencode:\(sid)",
                kind: .opencode,
                title: workspace,
                snippet: snippet.isEmpty ? (sessionTitle.isEmpty ? "OpenCode session" : sessionTitle) : snippet,
                model: model,
                lastModified: modified
            )
            sess.prompt = sessionTitle
            sess.threadID = sid
            sess.isLive = isLive
            sess.orcaBusy = isBusy
            sess.needsAttention = isLive && needsDecision
            sess.lastActivity = modified
            out.append(sess)
        }
        return out
    }

    /// Scans standalone Antigravity Desktop, IDE, and CLI sessions under ~/.gemini/antigravity*/brain/.
    func scanStandaloneAntigravity(excludingIDs: Set<String>, now: Date = Date()) -> [AgentSession] {
        let roots: [(rel: String, label: String)] = [
            (".gemini/antigravity/brain", "AGY Desktop"),
            (".gemini/antigravity-ide/brain", "AGY IDE"),
            (".gemini/antigravity-cli/brain", "AGY CLI"),
        ]
        var out: [AgentSession] = []
        for (rel, label) in roots {
            let brainRoot = home.appendingPathComponent(rel)
            guard let convDirs = try? fm.contentsOfDirectory(
                at: brainRoot,
                includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for dir in convDirs {
                let convID = dir.lastPathComponent
                if convID == "tempmediaStorage" || excludingIDs.contains(convID) { continue }
                let transcript = dir.appendingPathComponent(".system_generated/logs/transcript.jsonl")
                let targetFile = fm.fileExists(atPath: transcript.path) ? transcript : dir
                guard let mtime = (try? targetFile.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else { continue }
                if now.timeIntervalSince(mtime) > 6 * 3600 { continue }

                let info: (snippet: String, model: String, prompt: String, activity: Date?) =
                    fm.fileExists(atPath: transcript.path) ? tailInfo(of: transcript) : (snippet: "", model: "", prompt: "", activity: nil)
                let recentlyActive = now.timeIntervalSince(mtime) < 25
                var sess = AgentSession(
                    id: "agy-standalone:\(convID)",
                    kind: .antigravity,
                    title: label,
                    snippet: info.snippet.isEmpty ? "\(label) session" : info.snippet,
                    model: info.model.isEmpty ? label : info.model,
                    lastModified: mtime
                )
                sess.prompt = info.prompt
                sess.threadID = convID
                sess.isLive = recentlyActive
                sess.lastActivity = mtime
                out.append(sess)
            }
        }
        return out
    }

    /// Resolves a human-friendly workspace/bot display title from an Orca workspaceId.
    static func resolveOrcaWorkspaceTitle(
        workspaceId: String,
        botName: String?,
        worktreeNames: [String: String]
    ) -> String {
        if let b = botName?.trimmingCharacters(in: .whitespacesAndNewlines), !b.isEmpty {
            return b
        }
        if let mapped = worktreeNames[workspaceId]?.trimmingCharacters(in: .whitespacesAndNewlines), !mapped.isEmpty {
            return mapped
        }
        let segments = workspaceId.components(separatedBy: "::")
        if let pathSeg = segments.last(where: { $0.hasPrefix("/") || $0.hasPrefix("~") }) {
            let base = (pathSeg as NSString).lastPathComponent
            if !base.isEmpty { return base }
            return pathSeg
        }
        if workspaceId.hasPrefix("folder:") { return "Orca Folder" }
        if workspaceId.hasPrefix("workspace:") { return "Orca Workspace" }
        let fallback = (workspaceId as NSString).lastPathComponent
        return fallback.isEmpty ? "Orca" : fallback
    }

    private func loadWorktreeDisplayNames() -> [String: String] {
        let path = worktreeHistoryPathOverride ?? home
            .appendingPathComponent("Library/Application Support/orca/orca-usage-worktree-history.json")
            .path
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pairs = obj["worktrees"] as? [[Any]] else { return [:] }
        var map: [String: String] = [:]
        for pair in pairs where pair.count >= 2 {
            if let id = pair[0] as? String,
               let name = pair[1] as? String {
                let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                if !id.isEmpty && !trimmed.isEmpty {
                    map[id] = trimmed
                }
            }
        }
        return map
    }

    private func loadBotNamesByID() -> [String: String] {
        let root = botsDirOverride ?? home.appendingPathComponent(".orca/bots")
        guard let dirs = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [:] }
        var map: [String: String] = [:]
        for dir in dirs {
            let botJSON = dir.appendingPathComponent("bot.json")
            guard let data = try? Data(contentsOf: botJSON),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = obj["id"] as? String,
                  let name = obj["name"] as? String else { continue }
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !id.isEmpty && !trimmed.isEmpty {
                map[id] = trimmed
            }
        }
        return map
    }

    private func loadBotLookAroundSessions() -> [String: String] {
        let path = botLookAroundPathOverride ?? home
            .appendingPathComponent("Library/Application Support/orca/bot-look-around.json")
            .path
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let bots = obj["bots"] as? [String: Any] else { return [:] }
        var map: [String: String] = [:]
        for (botID, value) in bots {
            guard let botObj = value as? [String: Any],
                  let tidy = botObj["tidyUp"] as? [String: Any],
                  let runs = tidy["runs"] as? [[String: Any]] else { continue }
            for run in runs {
                if let sid = run["sessionId"] as? String, !sid.isEmpty {
                    map[sid] = botID
                }
            }
        }
        return map
    }

    private func loadBotItemsState(now: Date) -> (chatToBotID: [String: String], needsYouByChat: [String: (title: String, updatedAtMs: Int64)]) {
        let dbPath = botItemsDBPathOverride ?? home
            .appendingPathComponent("Library/Application Support/orca/bot-items.sqlite")
            .path
        guard fm.fileExists(atPath: dbPath) else { return ([:], [:]) }
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(dbPath, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return ([:], [:])
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 200)

        var chatToBotID: [String: String] = [:]
        var mapStmt: OpaquePointer?
        let mapSQL = "SELECT DISTINCT chat_id, owner_bot_id FROM items WHERE chat_id != '' AND owner_bot_id != '';"
        if sqlite3_prepare_v2(db, mapSQL, -1, &mapStmt, nil) == SQLITE_OK, let mapStmt {
            defer { sqlite3_finalize(mapStmt) }
            while sqlite3_step(mapStmt) == SQLITE_ROW {
                guard let cPtr = sqlite3_column_text(mapStmt, 0),
                      let bPtr = sqlite3_column_text(mapStmt, 1) else { continue }
                let cid = String(cString: cPtr)
                let bid = String(cString: bPtr)
                if !cid.isEmpty && !bid.isEmpty {
                    chatToBotID[cid] = bid
                }
            }
        }

        var needsYouByChat: [String: (title: String, updatedAtMs: Int64)] = [:]
        var nyStmt: OpaquePointer?
        let nySQL = "SELECT chat_id, COALESCE(title, ''), COALESCE(last_activity_at, 0) FROM items WHERE status = 'needs_you' AND (snoozed_until IS NULL OR snoozed_until <= ?) ORDER BY last_activity_at DESC;"
        if sqlite3_prepare_v2(db, nySQL, -1, &nyStmt, nil) == SQLITE_OK, let nyStmt {
            defer { sqlite3_finalize(nyStmt) }
            sqlite3_bind_int64(nyStmt, 1, Int64(now.timeIntervalSince1970 * 1000))
            while sqlite3_step(nyStmt) == SQLITE_ROW {
                guard let cPtr = sqlite3_column_text(nyStmt, 0) else { continue }
                let cid = String(cString: cPtr)
                guard !cid.isEmpty, needsYouByChat[cid] == nil else { continue }
                let title = sqlite3_column_text(nyStmt, 1).map { String(cString: $0) } ?? ""
                let updatedAtMs = sqlite3_column_int64(nyStmt, 2)
                needsYouByChat[cid] = (title: title, updatedAtMs: updatedAtMs)
            }
        }

        return (chatToBotID, needsYouByChat)
    }

    /// Reads Orca's local SQLite session store in read-only mode to discover
    /// AGY (Antigravity), Grok, Codex, Claude, and OpenCode sessions running inside Orca.
    func scanOrca(now: Date = Date()) -> [AgentSession] {
        let dbPath = orcaDBPathOverride ?? home
            .appendingPathComponent("Library/Application Support/orca/agent-session-domain.db")
            .path
        guard fm.fileExists(atPath: dbPath) else { return [] }
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(dbPath, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return []
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 200)

        let worktreeNames = loadWorktreeDisplayNames()
        let botNamesByID = loadBotNamesByID()
        let lookAroundMap = loadBotLookAroundSessions()
        let botItemsState = loadBotItemsState(now: now)
        let chatToBotID = lookAroundMap.merging(botItemsState.chatToBotID) { _, newer in newer }

        let sql = """
        SELECT
          r.session_id,
          COALESCE(json_extract(r.record_json, '$.provider'), ''),
          COALESCE(json_extract(r.record_json, '$.conversationName'), ''),
          COALESCE(json_extract(r.record_json, '$.location.workspaceId'), ''),
          COALESCE(json_extract(r.record_json, '$.lease.claimStatus'), ''),
          COALESCE(json_extract(r.record_json, '$.lease.ownerProcess.pid'), 0),
          COALESCE(r.adopted_native_id, ''),
          COALESCE(json_extract(r.record_json, '$.providerHandleChain[#-1].handle.resumeCursor'), ''),
          COALESCE(
            CASE WHEN c.derived_turn_item_id IS NOT NULL AND c.derived_turn_item_id != '' THEN c.last_activity_at END,
            (SELECT CAST(MAX(ji.turn_completed_at) AS INTEGER) FROM journal_items ji WHERE ji.session_id = r.session_id AND ji.turn_completed_at > 0),
            0
          ),
          CASE WHEN c.derived_turn_item_id IS NOT NULL AND c.derived_turn_item_id != '' THEN 1 ELSE 0 END,
          CASE WHEN EXISTS (
            SELECT 1 FROM journal_items ji
            WHERE ji.session_id = r.session_id
              AND ji.lifecycle_state = 'running'
              AND (
                ji.payload_json LIKE '%ask_question%'
                OR ji.payload_json LIKE '%permission%'
                OR ji.payload_json LIKE '%approval%'
                OR ji.payload_json LIKE '%request_user_input%'
                OR ji.payload_json LIKE '%awaiting%'
              )
          ) THEN 1 ELSE 0 END,
          COALESCE((
            SELECT COALESCE(
              json_extract(ji.payload_json, '$.body.blocks[0].text'),
              json_extract(ji.payload_json, '$.body.text'),
              ''
            )
            FROM journal_items ji
            WHERE ji.session_id = r.session_id
              AND ji.kind = 'message'
              AND ji.message_role = 'assistant'
            ORDER BY ji.sequence DESC
            LIMIT 1
          ), '')
        FROM agent_session_records r
        LEFT JOIN journal_chat_state c ON r.session_id = c.session_id
        ORDER BY COALESCE(c.last_activity_at, json_extract(r.record_json, '$.updatedAt'), 0) DESC
        LIMIT 25;
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }

        func colStr(_ idx: Int32) -> String {
            guard let ptr = sqlite3_column_text(stmt, idx) else { return "" }
            return String(cString: ptr)
        }

        struct OrcaRow {
            let sid: String
            let provider: String
            let convName: String
            let workspaceId: String
            let claimStatus: String
            let pid: Int32
            let nativeId: String
            let resumeCursor: String
            let tsMs: Int64
            let isBusy: Bool
            let needsDecision: Bool
            let rawReply: String
        }

        var rows: [OrcaRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            rows.append(OrcaRow(
                sid: colStr(0),
                provider: colStr(1).lowercased(),
                convName: colStr(2).trimmingCharacters(in: .whitespacesAndNewlines),
                workspaceId: colStr(3),
                claimStatus: colStr(4),
                pid: Int32(sqlite3_column_int(stmt, 5)),
                nativeId: colStr(6),
                resumeCursor: colStr(7),
                tsMs: sqlite3_column_int64(stmt, 8),
                isBusy: sqlite3_column_int(stmt, 9) == 1,
                needsDecision: sqlite3_column_int(stmt, 10) == 1,
                rawReply: colStr(11)
            ))
        }

        var folderToBotID: [String: String] = [:]
        for row in rows where row.workspaceId.hasPrefix("folder:") {
            if let bid = chatToBotID[row.sid], folderToBotID[row.workspaceId] == nil {
                folderToBotID[row.workspaceId] = bid
            }
        }

        var out: [AgentSession] = []
        for row in rows {
            let cleanReply = cleanMarkdownPreview(row.rawReply)
            let needsYou = botItemsState.needsYouByChat[row.sid]
            let hasBotNeedsYou = (needsYou != nil)
            // Skip sessions that have never completed a turn, aren't busy, and have no pending bot needs_you item
            if row.tsMs == 0 && !row.isBusy && !hasBotNeedsYou { continue }

            let kind: AgentKind
            switch row.provider {
            case "antigravity", "agy": kind = .antigravity
            case "grok": kind = .grok
            case "codex": kind = .codex
            case "claude", "claude-code": kind = .claude
            case "opencode", "opencode2": kind = .opencode
            default: continue
            }

            let botID = chatToBotID[row.sid] ?? (row.workspaceId.hasPrefix("folder:") ? folderToBotID[row.workspaceId] : nil)
            let botName = botID.flatMap { botNamesByID[$0] }
            let title = Self.resolveOrcaWorkspaceTitle(workspaceId: row.workspaceId, botName: botName, worktreeNames: worktreeNames)

            var model = ""
            if let data = row.resumeCursor.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let m = obj["model"] as? String {
                model = m
            }

            let pidAlive = row.pid > 0 && (kill(row.pid, 0) == 0 || errno == EPERM)
            let isLive = (row.claimStatus == "live") && (row.pid == 0 || pidAlive)
            let baseModified = row.tsMs > 0 ? Date(timeIntervalSince1970: TimeInterval(row.tsMs) / 1000.0) : Date.distantPast
            let modified: Date
            if let ny = needsYou, ny.updatedAtMs > 0 {
                let nyDate = Date(timeIntervalSince1970: TimeInterval(ny.updatedAtMs) / 1000.0)
                modified = max(baseModified, nyDate)
            } else {
                modified = baseModified
            }

            let snippet: String
            if !cleanReply.isEmpty {
                snippet = cleanReply
            } else if let ny = needsYou, !ny.title.isEmpty {
                snippet = ny.title
            } else {
                snippet = row.convName.isEmpty ? "Orca \(kind.rawValue) session" : row.convName
            }

            var sess = AgentSession(
                id: "orca:\(row.sid)",
                kind: kind,
                title: title,
                snippet: snippet,
                model: model.isEmpty ? "Orca" : model,
                lastModified: modified
            )
            sess.prompt = row.convName
            sess.threadID = row.nativeId
            sess.isLive = isLive
            sess.orcaBusy = row.isBusy
            sess.needsAttention = (isLive && row.needsDecision) || hasBotNeedsYou
            sess.isOrca = true
            sess.orcaSessionID = row.sid
            sess.orcaWorkspaceID = row.workspaceId
            sess.orcaBotName = botName ?? ""
            sess.lastActivity = modified
            out.append(sess)
        }
        return out
    }

    /// Strips markdown headings, bold markers, code fences, and newlines for crisp speech-bubble previews.
    func cleanMarkdownPreview(_ raw: String) -> String {
        var s = raw
            .replacingOccurrences(of: #"```[\s\S]*?```"#, with: " [代码] ", options: .regularExpression)
            .replacingOccurrences(of: #"\[([^\]]+)\]\([^)]+\)"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: #"(?m)^#{1,6}\s*"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?m)^[-*>]\s*"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "---", with: " ")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if s.count > 110 { s = String(s.prefix(110)) + "…" }
        return s
    }

    /// Fold Codex subagent rollouts under their root thread as children.
    func groupCodex(_ nodes: [AgentSession]) -> [AgentSession] {
        let byID = Dictionary(nodes.map { ($0.threadID, $0) }, uniquingKeysWith: { a, b in
            a.lastModified >= b.lastModified ? a : b
        })
        func rootKey(_ n: AgentSession) -> String {
            var cur = n, hops = 0
            while let p = cur.parentID, hops < 10 {
                guard let parent = byID[p] else { return p }  // parent aged out: group under its id anyway
                cur = parent; hops += 1
            }
            return cur.threadID
        }
        var groups: [String: [AgentSession]] = [:]
        for n in nodes { groups[rootKey(n), default: []].append(n) }
        var out: [AgentSession] = []
        for (key, members) in groups {
            var parent = byID[key] ?? members.sorted { $0.lastModified > $1.lastModified }[0]
            var kids = members.filter { $0.threadID != parent.threadID }
            kids.sort { $0.lastModified > $1.lastModified }
            // One codex process serves the whole thread group but holds only
            // its most recently opened rollout fd — so liveness observed on
            // any member means the shared process is alive for all of them.
            if parent.isLive || kids.contains(where: { $0.isLive }) {
                parent.isLive = true
                for i in kids.indices { kids[i].isLive = true }
            }
            parent.children = kids
            out.append(parent)
        }
        return out
    }

    func scanClaude(live: Set<String>, cwdCounts: [String: Int], now: Date = Date()) -> [AgentSession] {
        var out: [AgentSession] = []
        let root = home.appendingPathComponent(".claude/projects")
        guard let projects = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return out }
        for proj in projects {
            guard let files = try? fm.contentsOfDirectory(at: proj, includingPropertiesForKeys: [.contentModificationDateKey]) else { continue }
            var dated: [(URL, Date)] = files.compactMap { f in
                guard f.pathExtension == "jsonl",
                      let m = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else { return nil }
                return (f, m)
            }
            dated.sort { $0.1 > $1.1 }
            // cwd fallback: N claude processes in this project dir make its N
            // newest transcripts live (claude keeps no transcript fd open)
            let liveByCwd = cwdCounts[proj.lastPathComponent] ?? 0
            for (idx, (f, mtime)) in dated.enumerated() {
                let projName = proj.lastPathComponent.split(separator: "-").last.map(String.init) ?? proj.lastPathComponent
                let info = tailInfo(of: f)
                var sess = AgentSession(id: f.path, kind: .claude, title: projName,
                                        snippet: info.snippet, model: info.model, lastModified: mtime)
                sess.prompt = info.prompt
                sess.lastActivity = info.activity
                sess.isLive = live.contains(f.path) || idx < liveByCwd
                sess.children = claudeSubagents(sessionFile: f, parentLive: sess.isLive, now: now)
                out.append(sess)
            }
        }
        return out
    }

    func scanCodex(live: Set<String>, now: Date = Date()) -> [AgentSession] {
        var out: [AgentSession] = []
        let root = home.appendingPathComponent(".codex/sessions")
        guard let en = fm.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) else { return out }
        for case let f as URL in en where f.pathExtension == "jsonl" {
            guard let mtime = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else { continue }
            // Skip old files early to avoid reading them
            if now.timeIntervalSince(mtime) > 6 * 3600 { continue }
            let meta = codexMeta(of: f)
            let info = tailInfo(of: f)
            // Use REAL last message timestamp (info.activity) instead of file mtime,
            // so merely clicking/viewing an old Codex thread never marks it as active!
            let realTime = info.activity ?? mtime
            if now.timeIntervalSince(realTime) > 6 * 3600 && !live.contains(f.path) { continue }
            var sess = AgentSession(id: f.path, kind: .codex, title: meta.title,
                                    snippet: cleanMarkdownPreview(info.snippet), model: info.model, lastModified: realTime)
            sess.prompt = info.prompt
            // Support both CLI Codex (open fd) and Codex Desktop (recent REAL message activity)
            sess.isLive = live.contains(f.path) || (info.activity.map { now.timeIntervalSince($0) < 25 } ?? false)
            sess.lastActivity = info.activity
            sess.threadID = meta.id
            sess.parentID = meta.parentID
            sess.nickname = meta.nickname
            out.append(sess)
        }
        return out
    }

    /// Claude Code subagent transcripts live in <proj>/<session-uuid>/subagents/agent-*.jsonl
    private func claudeSubagents(sessionFile f: URL, parentLive: Bool, now: Date = Date()) -> [AgentSession] {
        let dir = f.deletingPathExtension().appendingPathComponent("subagents")
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return [] }
        var kids: [AgentSession] = []
        for c in files where c.pathExtension == "jsonl" {
            guard let mtime = (try? c.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                  now.timeIntervalSince(mtime) < 6 * 3600 else { continue }
            let info = tailInfo(of: c)
            var kid = AgentSession(id: c.path, kind: .claude, title: "subagent",
                                   snippet: info.snippet, model: info.model, lastModified: mtime)
            // no nicknames here — label with the task it was given
            kid.nickname = info.prompt.isEmpty ? "subagent" : String(info.prompt.prefix(40))
            // subagents share the parent process (open-vibe-island tracks them
            // as parent metadata) — liveness inherits, busyness from writes
            kid.isLive = parentLive
            kid.lastActivity = info.activity
            kids.append(kid)
        }
        return kids.sorted { $0.lastModified > $1.lastModified }
    }

    private func codexMeta(of file: URL) -> (title: String, id: String, parentID: String?, nickname: String?) {
        guard let fh = try? FileHandle(forReadingFrom: file) else { return ("Codex", file.path, nil, nil) }
        defer { try? fh.close() }
        let head = fh.readData(ofLength: 262_144)
        guard let line = String(data: head, encoding: .utf8)?.split(separator: "\n").first,
              let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              let payload = obj["payload"] as? [String: Any] else { return ("Codex", file.path, nil, nil) }
        let title = ((payload["cwd"] as? String).map { ($0 as NSString).lastPathComponent }) ?? "Codex"
        let id = (payload["id"] as? String) ?? file.path
        let parentID = payload["parent_thread_id"] as? String
        let nickname = (((payload["source"] as? [String: Any])?["subagent"] as? [String: Any])?["thread_spawn"] as? [String: Any])?["agent_nickname"] as? String
        return (title, id, parentID, nickname)
    }

    private static let isoParser: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoParserNoFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// Read the tail of a jsonl transcript: last human-readable text + model
    /// name + timestamp of the last conversational (user/assistant) entry.
    func tailInfo(of file: URL) -> (snippet: String, model: String, prompt: String, activity: Date?) {
        guard let fh = try? FileHandle(forReadingFrom: file) else { return ("", "", "", nil) }
        defer { try? fh.close() }
        let size = (try? fh.seekToEnd()) ?? 0
        let readLen: UInt64 = min(size, 131_072)
        try? fh.seek(toOffset: size - readLen)
        guard let data = try? fh.readToEnd(),
              let text = String(data: data, encoding: .utf8) else { return ("", "", "", nil) }
        var snippet = "", model = "", prompt = ""
        var activity: Date?
        for line in text.split(separator: "\n").reversed() {
            if model.isEmpty, let r = line.range(of: #""model":"([^"]+)""#, options: .regularExpression) {
                model = String(line[r].dropFirst(9).dropLast(1))
                model = model.replacingOccurrences(of: "claude-", with: "")
            }
            if snippet.isEmpty || prompt.isEmpty || activity == nil,
               let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] {
                if snippet.isEmpty, let s = extractText(obj) { snippet = s }
                if prompt.isEmpty, let p = extractUserPrompt(obj) { prompt = p }
                // "system" entries (away_summary, compaction notes, resume metadata…) are
                // housekeeping, not real conversation turns
                if activity == nil, let ty = obj["type"] as? String,
                   let ts = obj["timestamp"] as? String {
                    let isClaudeMsg = (ty == "user" || ty == "assistant")
                    let pType = (obj["payload"] as? [String: Any])?["type"] as? String
                    let isCodexMsg = (ty == "event_msg" && (pType == "user_message" || pType == "agent_message"))
                        || (ty == "response_item" && pType == "message")
                    if isClaudeMsg || isCodexMsg {
                        activity = Self.isoParser.date(from: ts) ?? Self.isoParserNoFrac.date(from: ts)
                    }
                }
            }
            if !snippet.isEmpty && !model.isEmpty && !prompt.isEmpty && activity != nil { break }
        }
        if model.isEmpty, size > readLen {
            // model can appear only early in long transcripts — check the head too
            try? fh.seek(toOffset: 0)
            if let head = try? fh.read(upToCount: 65_536),
               let headText = String(data: head, encoding: .utf8),
               let r = headText.range(of: #""model":"([^"]+)""#, options: .regularExpression) {
                model = String(headText[r].dropFirst(9).dropLast(1))
                    .replacingOccurrences(of: "claude-", with: "")
            }
        }
        return (snippet, model, prompt, activity)
    }

    /// The user's own message, if this line is one.
    private func extractUserPrompt(_ obj: [String: Any]) -> String? {
        // Codex: {"payload":{"type":"user_message","message":"..."}}
        if let payload = obj["payload"] as? [String: Any],
           payload["type"] as? String == "user_message",
           let m = payload["message"] as? String { return clean(m) }
        // Claude: {"type":"user","message":{"content":"..." | [{"type":"text","text":...}]}}
        if obj["type"] as? String == "user", let msg = obj["message"] as? [String: Any] {
            if let c = msg["content"] as? String { return clean(c) }
            if let arr = msg["content"] as? [[String: Any]] {
                for part in arr where part["type"] as? String == "text" {
                    if let t = part["text"] as? String { return clean(t) }
                }
            }
        }
        return nil
    }

    private func extractText(_ obj: [String: Any]) -> String? {
        // Claude: {"message": {"content": [{"type":"text","text":...}] | "..."}}
        var content: Any? = nil
        if let msg = obj["message"] as? [String: Any] { content = msg["content"] }
        // Codex: {"payload": {"content": [...]}} or nested message
        if content == nil, let payload = obj["payload"] as? [String: Any] {
            content = payload["content"] ?? (payload["message"] as? [String: Any])?["content"]
        }
        if let s = content as? String { return clean(s) }
        if let arr = content as? [[String: Any]] {
            for part in arr.reversed() {
                if let t = part["text"] as? String { return clean(t) }
            }
        }
        return nil
    }

    private func clean(_ s: String) -> String? {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty || t.hasPrefix("<") || t.hasPrefix("{") { return nil }  // skip system-reminder / tool json
        t = t.replacingOccurrences(of: "\n", with: " ")
        if t.count > 90 { t = String(t.prefix(90)) + "…" }
        return t
    }
}

// MARK: - Peeko-inspired Soft Gradient Buddy Art

enum BuddyMood {
    case attention // needs user decision / approval: amber glow + ? badge
    case working   // bouncy, glancing eyes, active glow
    case done      // happy ^ ^ eyes + clean green check badge
    case idle      // calm, dimmed, sleeping eyes
    case sleeping  // cozy closed eyes, resting beside notch
}

enum BuddyShape: Int, CaseIterable {
    case cloud = 0
    case star
    case squircle
    case clover
    case arch
    case droplet
}

struct ActiveBuddy: Equatable {
    let id: String
    let kind: AgentKind
    let variant: Int
    let mood: BuddyMood
}

enum BuddyArt {
    /// Stable deterministic variant index (0..<6) for a session ID so each session keeps its own shape & gradient.
    static func variant(for sessionID: String) -> Int {
        var h: UInt64 = 14695981039346656037
        for b in sessionID.utf8 {
            h ^= UInt64(b)
            h = h &* 1099511628211
        }
        return Int(h % 6)
    }

    /// 6 cohesive dreamy luminous gradient palettes inspired by Peeko's Gradient series.
    static func palette(variant: Int) -> (c1: NSColor, c2: NSColor, c3: NSColor) {
        let idx = abs(variant) % 6
        switch idx {
        case 0:
            // Powder-cyan -> sky cornflower -> soft periwinkle-lilac
            return (
                NSColor(red: 0.52, green: 0.90, blue: 1.00, alpha: 1),
                NSColor(red: 0.32, green: 0.62, blue: 1.00, alpha: 1),
                NSColor(red: 0.66, green: 0.56, blue: 1.00, alpha: 1)
            )
        case 1:
            // Sunlit apricot -> warm tangerine -> dreamy rose-coral
            return (
                NSColor(red: 1.00, green: 0.84, blue: 0.42, alpha: 1),
                NSColor(red: 1.00, green: 0.52, blue: 0.34, alpha: 1),
                NSColor(red: 1.00, green: 0.44, blue: 0.62, alpha: 1)
            )
        case 2:
            // Soft butter-lime -> fresh mint -> luminous aqua
            return (
                NSColor(red: 0.78, green: 0.96, blue: 0.48, alpha: 1),
                NSColor(red: 0.24, green: 0.86, blue: 0.66, alpha: 1),
                NSColor(red: 0.22, green: 0.76, blue: 0.90, alpha: 1)
            )
        case 3:
            // Soft lavender -> orchid-pink -> warm peach-blush
            return (
                NSColor(red: 0.74, green: 0.56, blue: 1.00, alpha: 1),
                NSColor(red: 1.00, green: 0.48, blue: 0.74, alpha: 1),
                NSColor(red: 1.00, green: 0.74, blue: 0.58, alpha: 1)
            )
        case 4:
            // Soft sky -> electric periwinkle -> lavender-violet
            return (
                NSColor(red: 0.54, green: 0.80, blue: 1.00, alpha: 1),
                NSColor(red: 0.52, green: 0.48, blue: 1.00, alpha: 1),
                NSColor(red: 0.88, green: 0.54, blue: 0.98, alpha: 1)
            )
        default:
            // Warm lemon -> juicy mango -> soft coral-pink
            return (
                NSColor(red: 1.00, green: 0.92, blue: 0.42, alpha: 1),
                NSColor(red: 1.00, green: 0.64, blue: 0.30, alpha: 1),
                NSColor(red: 1.00, green: 0.44, blue: 0.54, alpha: 1)
            )
        }
    }

    private static func smoothstep(_ x: CGFloat) -> CGFloat {
        let c = max(0, min(1, x))
        return c * c * (3 - 2 * c)
    }

    /// Natural gaze choreography: holds a look direction, then glides smoothly to the next.
    private static func gazeOffset(t: CGFloat, seed: CGFloat) -> (CGFloat, CGFloat) {
        let targets: [(CGFloat, CGFloat)] = [
            (0.22, 0.04),   // glancing right (toward notch)
            (0.22, 0.04),   // hold
            (-0.18, 0.08),  // curious glance up-left
            (-0.18, 0.08),  // hold
            (0.16, -0.08),  // glance down-right
            (0.0, 0.06),    // look slightly up
        ]
        let period: CGFloat = 1.6
        let shifted = max(0, t + seed)
        let idx = Int(floor(shifted / period)) % targets.count
        let nextIdx = (idx + 1) % targets.count
        let local = (shifted.truncatingRemainder(dividingBy: period)) / period
        let blend = local < 0.72 ? 0 : smoothstep((local - 0.72) / 0.28)
        let a = targets[idx], b = targets[nextIdx]
        return (a.0 + (b.0 - a.0) * blend, a.1 + (b.1 - a.1) * blend)
    }

    /// 6 distinct playful silhouettes (cloud, star, squircle, clover, arch, droplet).
    private static func shapePath(for shape: BuddyShape, in r: CGRect) -> CGPath {
        let cx = r.midX, cy = r.midY
        let w = r.width, h = r.height
        switch shape {
        case .cloud:
            let p = CGMutablePath()
            let rTop = w * 0.28, rLeft = w * 0.26, rRight = w * 0.25
            let baseY = cy - h * 0.12
            p.addEllipse(in: CGRect(x: cx - rTop, y: cy - h * 0.02, width: rTop * 2, height: rTop * 2))
            p.addEllipse(in: CGRect(x: cx - w * 0.44, y: baseY - rLeft * 0.65, width: rLeft * 2, height: rLeft * 1.9))
            p.addEllipse(in: CGRect(x: cx + w * 0.44 - rRight * 2, y: baseY - rRight * 0.65, width: rRight * 2, height: rRight * 1.9))
            p.addRoundedRect(in: CGRect(x: cx - w * 0.36, y: baseY - rLeft * 0.65, width: w * 0.72, height: h * 0.42),
                             cornerWidth: h * 0.18, cornerHeight: h * 0.18)
            return p

        case .star:
            let p = CGMutablePath()
            let lobes = 5, outerR = min(w, h) * 0.47, innerR = min(w, h) * 0.33, pts = 60
            for i in 0..<pts {
                let a = CGFloat(i) / CGFloat(pts) * 2 * .pi - .pi / 2
                let wave = (cos(a * CGFloat(lobes)) + 1) * 0.5
                let rad = innerR + (outerR - innerR) * pow(wave, 0.75)
                let pt = CGPoint(x: cx + cos(a) * rad, y: cy + sin(a) * rad)
                if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
            }
            p.closeSubpath()
            return p

        case .squircle:
            let box = CGRect(x: cx - w * 0.38, y: cy - h * 0.38, width: w * 0.76, height: h * 0.76)
            var tr = CGAffineTransform(translationX: cx, y: cy)
                .rotated(by: 0.16)
                .translatedBy(x: -cx, y: -cy)
            return CGPath(roundedRect: box, cornerWidth: w * 0.24, cornerHeight: h * 0.24, transform: &tr)

        case .clover:
            let p = CGMutablePath()
            let lobes = 4, outerR = min(w, h) * 0.46, innerR = min(w, h) * 0.31, pts = 60
            for i in 0..<pts {
                let a = CGFloat(i) / CGFloat(pts) * 2 * .pi + .pi / 4
                let wave = (cos(a * CGFloat(lobes)) + 1) * 0.5
                let rad = innerR + (outerR - innerR) * pow(wave, 0.8)
                let pt = CGPoint(x: cx + cos(a) * rad, y: cy + sin(a) * rad)
                if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
            }
            p.closeSubpath()
            return p

        case .arch:
            // Cute rainbow dome / rounded arch
            let p = CGMutablePath()
            let bw = w * 0.82, bh = h * 0.78
            let x0 = cx - bw / 2, y0 = cy - bh / 2
            p.move(to: CGPoint(x: x0, y: y0 + bh * 0.16))
            p.addQuadCurve(to: CGPoint(x: x0 + bw * 0.16, y: y0), control: CGPoint(x: x0, y: y0))
            p.addLine(to: CGPoint(x: x0 + bw * 0.84, y: y0))
            p.addQuadCurve(to: CGPoint(x: x0 + bw, y: y0 + bh * 0.16), control: CGPoint(x: x0 + bw, y: y0))
            p.addLine(to: CGPoint(x: x0 + bw, y: y0 + bh * 0.48))
            p.addArc(center: CGPoint(x: cx, y: y0 + bh * 0.48), radius: bw / 2, startAngle: 0, endAngle: .pi, clockwise: false)
            p.closeSubpath()
            return p

        case .droplet:
            // Chubby playful teardrop
            let p = CGMutablePath()
            let topPt = CGPoint(x: cx, y: cy + h * 0.46)
            let leftPt = CGPoint(x: cx - w * 0.40, y: cy - h * 0.12)
            let botPt = CGPoint(x: cx, y: cy - h * 0.44)
            let rightPt = CGPoint(x: cx + w * 0.40, y: cy - h * 0.12)
            p.move(to: topPt)
            p.addCurve(to: leftPt, control1: CGPoint(x: cx - w * 0.14, y: cy + h * 0.34), control2: CGPoint(x: cx - w * 0.42, y: cy + h * 0.10))
            p.addCurve(to: botPt, control1: CGPoint(x: cx - w * 0.38, y: cy - h * 0.34), control2: CGPoint(x: cx - w * 0.18, y: cy - h * 0.44))
            p.addCurve(to: rightPt, control1: CGPoint(x: cx + w * 0.18, y: cy - h * 0.44), control2: CGPoint(x: cx + w * 0.38, y: cy - h * 0.34))
            p.addCurve(to: topPt, control1: CGPoint(x: cx + w * 0.42, y: cy + h * 0.10), control2: CGPoint(x: cx + w * 0.14, y: cy + h * 0.34))
            p.closeSubpath()
            return p
        }
    }

    /// Draws vibrant multi-color gradient characters with big expressive white eyes & pupils (no mouth).
    static func draw(_ ctx: CGContext, variant: Int, in rect: CGRect, mood: BuddyMood, t: CGFloat) {
        ctx.saveGState()
        ctx.setShouldAntialias(true)
        ctx.setAllowsAntialiasing(true)

        let shape = BuddyShape(rawValue: abs(variant) % BuddyShape.allCases.count) ?? .cloud
        let pal = palette(variant: variant)
        let s = CGFloat(abs(variant) % 6) * 1.9
        let isStopped = (mood == .idle || mood == .sleeping)
        if isStopped {
            ctx.setAlpha(0.42)
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
            ctx.setAlpha(1.0)
        }

        let bounce: CGFloat
        let tilt: CGFloat
        let sx: CGFloat
        let sy: CGFloat
        switch mood {
        case .attention:
            let wave = sin(t * 3.2 + s)
            bounce = (wave * 0.5 + 0.5) * rect.height * 0.09
            tilt = sin(t * 2.2 + s) * 0.08
            sx = 1.0 - wave * 0.03
            sy = 1.0 + wave * 0.03
        case .working:
            let wave = sin(t * 2.4 + s)
            bounce = (wave * 0.5 + 0.5) * rect.height * 0.08
            tilt = sin(t * 1.5 + s) * 0.075
            sx = 1.0 - wave * 0.035
            sy = 1.0 + wave * 0.035
        case .done, .idle, .sleeping:
            // Stopped / done buddies stay completely calm and still
            bounce = 0
            tilt = 0
            sx = 1.0
            sy = 1.0
        }

        let size = min(rect.width, rect.height) * 0.84
        let cx = rect.midX
        let cy = rect.midY + bounce - rect.height * 0.02
        let shapeRect = CGRect(x: cx - size / 2, y: cy - size / 2, width: size, height: size)

        ctx.translateBy(x: cx, y: cy)
        ctx.rotate(by: tilt)
        ctx.scaleBy(x: sx, y: sy)
        ctx.translateBy(x: -cx, y: -cy)

        let path = shapePath(for: shape, in: shapeRect)

        // Dreamy soft colored Gaussian glow/shadow (Peeko style!) instead of a flat circle ring
        if !isStopped {
            let pulse = (mood == .working || mood == .attention) ? (sin(t * 2.8 + s) * 0.5 + 0.5) : 0.4
            let shadowColor: CGColor
            if mood == .attention {
                shadowColor = NSColor(red: 1.00, green: 0.72, blue: 0.16, alpha: 0.65 + 0.25 * pulse).cgColor
            } else if mood == .done {
                shadowColor = NSColor(red: 0.14, green: 0.84, blue: 0.50, alpha: 0.50).cgColor
            } else {
                shadowColor = pal.c2.withAlphaComponent(0.45 + 0.25 * pulse).cgColor
            }
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -1), blur: size * (0.24 + 0.10 * pulse), color: shadowColor)
            ctx.setFillColor(pal.c2.cgColor)
            ctx.addPath(path)
            ctx.fillPath()
            ctx.restoreGState()
        }

        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()

        let cs = CGColorSpaceCreateDeviceRGB()
        let c1 = isStopped ? NSColor(white: 0.62, alpha: 1).cgColor : pal.c1.cgColor
        let c2 = isStopped ? NSColor(white: 0.44, alpha: 1).cgColor : pal.c2.cgColor
        let c3 = isStopped ? NSColor(white: 0.34, alpha: 1).cgColor : pal.c3.cgColor
        if let lin = CGGradient(
            colorsSpace: cs,
            colors: [c1, c2, c3] as CFArray,
            locations: [0.0, 0.50, 1.0]
        ) {
            ctx.drawLinearGradient(
                lin,
                start: CGPoint(x: shapeRect.minX + size * 0.10, y: shapeRect.maxY),
                end: CGPoint(x: shapeRect.maxX - size * 0.08, y: shapeRect.minY),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }
        if !isStopped, let rad1 = CGGradient(
            colorsSpace: cs,
            colors: [pal.c1.withAlphaComponent(0.70).cgColor, pal.c1.withAlphaComponent(0.0).cgColor] as CFArray,
            locations: [0.0, 1.0]
        ) {
            let p1 = CGPoint(x: shapeRect.minX + size * 0.28, y: shapeRect.maxY - size * 0.25)
            ctx.drawRadialGradient(rad1, startCenter: p1, startRadius: 0,
                                   endCenter: p1, endRadius: size * 0.62, options: [])
        }
        if !isStopped, let rad2 = CGGradient(
            colorsSpace: cs,
            colors: [pal.c3.withAlphaComponent(0.55).cgColor, pal.c3.withAlphaComponent(0.0).cgColor] as CFArray,
            locations: [0.0, 1.0]
        ) {
            let p2 = CGPoint(x: shapeRect.maxX - size * 0.20, y: shapeRect.minY + size * 0.22)
            ctx.drawRadialGradient(rad2, startCenter: p2, startRadius: 0,
                                   endCenter: p2, endRadius: size * 0.55, options: [])
        }
        ctx.restoreGState()

        let eyeW = size * 0.235
        let eyeH = size * 0.265
        let eyeGap = eyeW * 0.90
        let eyeY = cy + (shape == .cloud || shape == .droplet ? -size * 0.07 : -size * 0.01)
        let leftEyeX = cx - eyeGap * 0.5
        let rightEyeX = cx + eyeGap * 0.5

        let blinkCycle = (t + s).truncatingRemainder(dividingBy: 4.4)
        let isBlinking = (mood == .working || mood == .idle) && blinkCycle > 4.26

        for ex in [leftEyeX, rightEyeX] {
            let eRect = CGRect(x: ex - eyeW / 2, y: eyeY - eyeH / 2, width: eyeW, height: eyeH)
            ctx.setFillColor(NSColor.white.cgColor)
            ctx.fillEllipse(in: eRect)
        }

        let ink = NSColor(red: 0.08, green: 0.09, blue: 0.12, alpha: 1).cgColor
        ctx.setFillColor(ink)
        ctx.setStrokeColor(ink)
        ctx.setLineCap(.round)
        ctx.setLineWidth(max(1.2, size * 0.06))

        switch mood {
        case .done:
            let arcR = eyeW * 0.30
            for ex in [leftEyeX, rightEyeX] {
                ctx.beginPath()
                ctx.addArc(center: CGPoint(x: ex, y: eyeY - arcR * 0.32), radius: arcR,
                           startAngle: 0.15 * .pi, endAngle: 0.85 * .pi, clockwise: false)
                ctx.strokePath()
            }
        case .sleeping, .idle:
            let arcR = eyeW * 0.28
            for ex in [leftEyeX, rightEyeX] {
                ctx.beginPath()
                ctx.addArc(center: CGPoint(x: ex, y: eyeY + arcR * 0.25), radius: arcR,
                           startAngle: 1.15 * .pi, endAngle: 1.85 * .pi, clockwise: false)
                ctx.strokePath()
            }
        case .working, .attention:
            if isBlinking && mood == .working {
                for ex in [leftEyeX, rightEyeX] {
                    ctx.beginPath()
                    ctx.move(to: CGPoint(x: ex - eyeW * 0.26, y: eyeY))
                    ctx.addLine(to: CGPoint(x: ex + eyeW * 0.26, y: eyeY))
                    ctx.strokePath()
                }
            } else {
                let gaze = (mood == .attention) ? (0.0, 0.05) : gazeOffset(t: t, seed: s)
                let lookX = gaze.0 * eyeW
                let lookY = gaze.1 * eyeH
                let pupilD = eyeW * (mood == .attention ? 0.62 : 0.58)
                for ex in [leftEyeX, rightEyeX] {
                    let px = ex + lookX
                    let py = eyeY + lookY
                    ctx.fillEllipse(in: CGRect(x: px - pupilD / 2, y: py - pupilD / 2, width: pupilD, height: pupilD))
                }
            }
        }

        // Amber ? badge when Waiting for User Decision
        if mood == .attention {
            let badgeD = size * 0.38
            let badgeRect = CGRect(x: shapeRect.maxX - badgeD * 0.78, y: shapeRect.minY, width: badgeD, height: badgeD)
            ctx.setFillColor(NSColor(red: 1.00, green: 0.70, blue: 0.14, alpha: 1).cgColor)
            ctx.fillEllipse(in: badgeRect)
            let qAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: badgeD * 0.72, weight: .heavy),
                .foregroundColor: NSColor(red: 0.10, green: 0.08, blue: 0.04, alpha: 1),
            ]
            let qStr = NSAttributedString(string: "?", attributes: qAttrs)
            let qSize = qStr.size()
            qStr.draw(at: NSPoint(x: badgeRect.midX - qSize.width / 2, y: badgeRect.midY - qSize.height / 2))
        }

        if mood == .working {
            let cw = size * 0.25, ch = size * 0.29
            let cardRect = CGRect(x: shapeRect.maxX - cw * 0.70, y: cy - ch * 0.75, width: cw, height: ch)
            let cardPath = CGPath(roundedRect: cardRect, cornerWidth: cw * 0.22, cornerHeight: cw * 0.22, transform: nil)
            ctx.setFillColor(NSColor(red: 0.10, green: 0.11, blue: 0.14, alpha: 0.96).cgColor)
            ctx.addPath(cardPath)
            ctx.fillPath()
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.85).cgColor)
            ctx.setLineWidth(max(0.8, cw * 0.11))
            for li in 0..<3 {
                let ly = cardRect.maxY - ch * (0.28 + CGFloat(li) * 0.22)
                let lineW = cw * (li == 2 ? 0.42 : 0.62)
                ctx.beginPath()
                ctx.move(to: CGPoint(x: cardRect.minX + cw * 0.18, y: ly))
                ctx.addLine(to: CGPoint(x: cardRect.minX + cw * 0.18 + lineW, y: ly))
                ctx.strokePath()
            }
        }

        if mood == .done {
            let badgeD = size * 0.34
            let badgeRect = CGRect(x: shapeRect.maxX - badgeD * 0.82, y: shapeRect.minY, width: badgeD, height: badgeD)
            ctx.setFillColor(NSColor(red: 0.14, green: 0.84, blue: 0.50, alpha: 1).cgColor)
            ctx.fillEllipse(in: badgeRect)
            ctx.setStrokeColor(NSColor.white.cgColor)
            ctx.setLineWidth(max(1.1, badgeD * 0.18))
            ctx.setLineJoin(.round)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: badgeRect.minX + badgeD * 0.24, y: badgeRect.midY))
            ctx.addLine(to: CGPoint(x: badgeRect.minX + badgeD * 0.43, y: badgeRect.minY + badgeD * 0.28))
            ctx.addLine(to: CGPoint(x: badgeRect.maxX - badgeD * 0.22, y: badgeRect.maxY - badgeD * 0.28))
            ctx.strokePath()
        }

        if isStopped {
            ctx.endTransparencyLayer()
        }
        ctx.restoreGState()
    }
}

/// Row icon: soft-gradient Peeko-inspired buddy with mood animation.
final class BuddyIconView: NSView {
    var mood: BuddyMood = .done
    var variant: Int = 0
    var t: CGFloat = 0 { didSet { needsDisplay = true } }
    override var intrinsicContentSize: NSSize { NSSize(width: 24, height: 24) }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        BuddyArt.draw(ctx, variant: variant, in: bounds, mood: mood, t: t)
    }
}

/// Asymmetric speech-bubble background view (4px top-left tail corner, 15px other corners) like iMessage/WeChat.
final class ChatBubbleView: NSView {
    var fillColor: NSColor = NSColor.white.withAlphaComponent(0.08) { didSet { needsDisplay = true } }
    var borderColor: NSColor = NSColor.white.withAlphaComponent(0.08) { didSet { needsDisplay = true } }
    var onClick: (() -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { onClick?() }

    override func draw(_ dirtyRect: NSRect) {
        let b = bounds.insetBy(dx: 0.5, dy: 0.5)
        let tl: CGFloat = 4
        let r: CGFloat = min(14, min(b.width, b.height) / 2)
        let path = NSBezierPath()
        // AppKit coordinates: minY = bottom, maxY = top
        path.move(to: NSPoint(x: b.minX + tl, y: b.maxY))
        path.line(to: NSPoint(x: b.maxX - r, y: b.maxY))
        path.appendArc(withCenter: NSPoint(x: b.maxX - r, y: b.maxY - r), radius: r, startAngle: 90, endAngle: 0, clockwise: true)
        path.line(to: NSPoint(x: b.maxX, y: b.minY + r))
        path.appendArc(withCenter: NSPoint(x: b.maxX - r, y: b.minY + r), radius: r, startAngle: 0, endAngle: -90, clockwise: true)
        path.line(to: NSPoint(x: b.minX + r, y: b.minY))
        path.appendArc(withCenter: NSPoint(x: b.minX + r, y: b.minY + r), radius: r, startAngle: -90, endAngle: -180, clockwise: true)
        path.line(to: NSPoint(x: b.minX, y: b.maxY - tl))
        path.appendArc(withCenter: NSPoint(x: b.minX + tl, y: b.maxY - tl), radius: tl, startAngle: 180, endAngle: 90, clockwise: true)
        path.close()
        fillColor.setFill()
        path.fill()
        borderColor.setStroke()
        path.lineWidth = 1
        path.stroke()
    }
}

/// Animated 3-dot typing indicator inside a Working speech bubble.
final class TypingDotsView: NSView {
    var t: CGFloat = 0 { didSet { needsDisplay = true } }
    var tint: NSColor = NSColor(red: 0.44, green: 0.82, blue: 1.0, alpha: 1)
    override var intrinsicContentSize: NSSize { NSSize(width: 34, height: 14) }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.setShouldAntialias(true)
        let d: CGFloat = 5.0
        let gap: CGFloat = 4.5
        let totalW = 3 * d + 2 * gap
        let x0 = (bounds.width - totalW) / 2
        for i in 0..<3 {
            let phase = t * 4.5 - CGFloat(i) * 0.75
            let lift = max(0, sin(phase)) * 3.2
            let alpha = 0.42 + 0.58 * max(0, sin(phase))
            ctx.setFillColor(tint.withAlphaComponent(alpha).cgColor)
            let x = x0 + CGFloat(i) * (d + gap)
            let y = bounds.midY - d / 2 + lift - 1.0
            ctx.fillEllipse(in: CGRect(x: x, y: y, width: d, height: d))
        }
    }
}

/// Clean subtle hairline separator.
final class SubtleSeparator: NSView {
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 1) }
    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.setFillColor(NSColor.white.withAlphaComponent(0.08).cgColor)
        ctx.fill(bounds)
    }
}

enum PanelMode: String {
    case activeOnly = "activeOnly"
    case chatFeed = "chatFeed"
}

struct ChatFeedEntry: Equatable {
    let id: String
    let sessionID: String
    let kind: AgentKind
    let variant: Int
    let workspace: String
    let sessionTitle: String
    let replyText: String
    let timestamp: Date
    let isOrca: Bool
    var orcaSessionID: String = ""
    var orcaWorkspaceID: String = ""
    var orcaBotName: String = ""
    var jumpTarget: SessionJumpTarget {
        SessionJumpTarget(
            isOrca: isOrca,
            kind: kind,
            orcaSessionID: orcaSessionID,
            orcaWorkspaceID: orcaWorkspaceID,
            orcaBotName: orcaBotName
        )
    }
}

// MARK: - Session list popover

final class SessionListController: NSViewController {
    var panelMode: PanelMode = .activeOnly {
        didSet {
            if panelMode != oldValue {
                lastFingerprint = ""
                rebuild()
                onLayoutChange?()
            }
        }
    }
    var chatFeed: [ChatFeedEntry] = [] {
        didSet {
            if panelMode == .chatFeed && chatFeed != oldValue {
                lastFingerprint = ""
                rebuild()
                onLayoutChange?()
            }
        }
    }
    var sessions: [AgentSession] = [] {
        didSet {
            let fp = makeFingerprint(sessions)
            if fp != lastFingerprint {
                lastFingerprint = fp
                rebuild()
                onLayoutChange?()
            }
        }
    }
    var doneSessionIDs: Set<String> = [] {
        didSet {
            if doneSessionIDs != oldValue {
                let fp = makeFingerprint(sessions)
                if fp != lastFingerprint {
                    lastFingerprint = fp
                    rebuild()
                    onLayoutChange?()
                }
            }
        }
    }
    var variantOverrides: [String: Int] = [:] {
        didSet {
            if variantOverrides != oldValue {
                let fp = makeFingerprint(sessions)
                if fp != lastFingerprint {
                    lastFingerprint = fp
                    rebuild()
                    onLayoutChange?()
                }
            }
        }
    }
    var onLayoutChange: (() -> Void)?
    var onSelectSession: ((AgentSession) -> Void)?
    private let outerStack = NSStackView()
    private let scrollView = NSScrollView()
    private let feedStack = NSStackView()
    var debugScrollView: NSScrollView { scrollView }
    var debugOuterStack: NSStackView { outerStack }
    var debugFeedStack: NSStackView { feedStack }
    private var scrollHeightConstraint: NSLayoutConstraint?
    private var icons: [BuddyIconView] = []
    private var typingViews: [TypingDotsView] = []
    private var animTimer: Timer?
    private var isPanelVisible = false
    private var expandedIDs = Set<String>()
    private var lastFingerprint = ""
    private let rowWidth: CGFloat = 436
    let maxFeedHeight: CGFloat = 340

    func setPanelVisible(_ visible: Bool) {
        isPanelVisible = visible
        if visible {
            startAnimTimerIfNeeded()
        } else {
            animTimer?.invalidate()
            animTimer = nil
        }
    }

    private func startAnimTimerIfNeeded() {
        guard isPanelVisible, animTimer == nil else { return }
        let hasAnimated = icons.contains { $0.mood == .working || $0.mood == .attention } || !typingViews.isEmpty
        guard hasAnimated else { return }
        animTimer = Timer.scheduledTimer(withTimeInterval: 0.06, repeats: true) { [weak self] _ in
            guard let self, self.isPanelVisible else { return }
            for icon in self.icons where icon.mood == .working || icon.mood == .attention {
                icon.t += 0.06
            }
            for tv in self.typingViews {
                tv.t += 0.06
            }
        }
    }

    private func makeFingerprint(_ list: [AgentSession]) -> String {
        let base = list.prefix(8).map { s in
            let bucket = Int(Date().timeIntervalSince(s.lastModified) / 60)
            let v = variantOverrides[s.id] ?? BuddyArt.variant(for: s.id)
            return "\(s.id)|\(s.anyAttention)|\(s.anyBusy)|\(s.anyLive)|\(s.snippet)|\(s.title)|\(bucket)|\(v)"
        }.joined(separator: ";")
        let doneKey = doneSessionIDs.sorted().joined(separator: ",")
        return "\(panelMode.rawValue)#\(chatFeed.count)#\(doneKey)#\(base)"
    }

    override func loadView() {
        let v = NSView()
        outerStack.orientation = .vertical
        outerStack.alignment = .leading
        outerStack.spacing = 8
        outerStack.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 12, right: 12)
        outerStack.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(outerStack)
        NSLayoutConstraint.activate([
            outerStack.topAnchor.constraint(equalTo: v.topAnchor),
            outerStack.bottomAnchor.constraint(equalTo: v.bottomAnchor),
            outerStack.leadingAnchor.constraint(equalTo: v.leadingAnchor),
            outerStack.trailingAnchor.constraint(equalTo: v.trailingAnchor),
        ])

        // Smart scroll container for chat messages (no scrollbar when short, smooth scroll when tall!)
        feedStack.orientation = .vertical
        feedStack.alignment = .leading
        feedStack.spacing = 9
        feedStack.edgeInsets = NSEdgeInsets(top: 2, left: 0, bottom: 2, right: 0)
        feedStack.translatesAutoresizingMaskIntoConstraints = false

        let clipDoc = NSView()
        clipDoc.translatesAutoresizingMaskIntoConstraints = false
        clipDoc.addSubview(feedStack)
        NSLayoutConstraint.activate([
            feedStack.topAnchor.constraint(equalTo: clipDoc.topAnchor),
            feedStack.bottomAnchor.constraint(equalTo: clipDoc.bottomAnchor),
            feedStack.leadingAnchor.constraint(equalTo: clipDoc.leadingAnchor),
            feedStack.trailingAnchor.constraint(equalTo: clipDoc.trailingAnchor),
            clipDoc.widthAnchor.constraint(equalToConstant: rowWidth),
        ])

        scrollView.documentView = clipDoc
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.widthAnchor.constraint(equalToConstant: rowWidth).isActive = true
        let hc = scrollView.heightAnchor.constraint(equalToConstant: 80)
        hc.isActive = true
        scrollHeightConstraint = hc

        view = v
    }

    private func brandColor(for kind: AgentKind) -> NSColor {
        switch kind {
        case .antigravity: return NSColor(red: 0.44, green: 0.82, blue: 1.00, alpha: 1)
        case .grok:        return NSColor(red: 1.00, green: 0.62, blue: 0.36, alpha: 1)
        case .codex:       return NSColor(red: 0.30, green: 0.90, blue: 0.68, alpha: 1)
        case .claude:      return NSColor(red: 1.00, green: 0.56, blue: 0.64, alpha: 1)
        case .opencode:    return NSColor(red: 0.72, green: 0.56, blue: 1.00, alpha: 1)
        }
    }

    private func rebuild() {
        outerStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        feedStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        icons.removeAll()
        typingViews.removeAll()

        let now = Date()
        let activeSessions = sessions.filter { $0.anyAttention || $0.anyBusy }

        // Group chat header bar
        let activeCount = activeSessions.count
        let roomTitle = label("AI 小队群聊", size: 12, color: NSColor.white.withAlphaComponent(0.90), weight: .semibold)
        var headerLeftViews: [NSView] = [roomTitle]
        if activeCount > 0 {
            let dot = NSView()
            dot.wantsLayer = true
            dot.layer?.cornerRadius = 2.5
            dot.layer?.backgroundColor = NSColor(red: 0.40, green: 0.83, blue: 1.0, alpha: 1).cgColor
            dot.translatesAutoresizingMaskIntoConstraints = false
            dot.widthAnchor.constraint(equalToConstant: 5).isActive = true
            dot.heightAnchor.constraint(equalToConstant: 5).isActive = true

            let badgeLbl = label("\(activeCount) 位发言中", size: 10, color: NSColor(red: 0.44, green: 0.84, blue: 1.0, alpha: 1), weight: .medium)
            let badgeStack = NSStackView(views: [dot, badgeLbl])
            badgeStack.orientation = .horizontal
            badgeStack.alignment = .centerY
            badgeStack.spacing = 4
            badgeStack.edgeInsets = NSEdgeInsets(top: 2, left: 7, bottom: 2, right: 7)
            badgeStack.wantsLayer = true
            badgeStack.layer?.backgroundColor = NSColor(red: 0.40, green: 0.83, blue: 1.0, alpha: 0.13).cgColor
            badgeStack.layer?.cornerRadius = 8
            headerLeftViews.append(badgeStack)
        }

        let modeTag = label(panelMode == .chatFeed ? "留痕模式" : "活跃模式", size: 9.5, color: NSColor.white.withAlphaComponent(0.32), weight: .medium)
        let hSpacer = NSView()
        hSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let header = NSStackView(views: headerLeftViews + [hSpacer, modeTag])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 8
        header.translatesAutoresizingMaskIntoConstraints = false
        header.widthAnchor.constraint(equalToConstant: rowWidth).isActive = true
        outerStack.addArrangedSubview(header)

        let topSep = SubtleSeparator()
        topSep.translatesAutoresizingMaskIntoConstraints = false
        outerStack.addArrangedSubview(topSep)
        topSep.widthAnchor.constraint(equalToConstant: rowWidth).isActive = true
        topSep.heightAnchor.constraint(equalToConstant: 1).isActive = true

        var shownInMainIDs = Set<String>()

        if panelMode == .chatFeed {
            // Mode 2: Group Chat Feed — every completed turn leaves a permanent chat bubble, newest at bottom!
            for entry in chatFeed.suffix(30) {
                feedStack.addArrangedSubview(feedEntryRow(for: entry))
            }
            for s in activeSessions {
                shownInMainIDs.insert(s.id)
                feedStack.addArrangedSubview(chatMessageRow(for: s))
            }
            if feedStack.arrangedSubviews.isEmpty {
                if let first = sessions.first {
                    shownInMainIDs.insert(first.id)
                    feedStack.addArrangedSubview(chatMessageRow(for: first))
                } else {
                    feedStack.addArrangedSubview(label("还没有群聊记录，发条消息唤醒小队吧…", size: 11.5, color: .secondaryLabelColor, weight: .regular))
                }
            }
        } else {
            // Mode 1: Active Only — active (working / attention / unacknowledged done / live < 3m) sessions
            let activeOrJustFinished = sessions.filter { s in
                s.anyAttention || s.anyBusy || doneSessionIDs.contains(s.id) || (s.anyLive && now.timeIntervalSince(s.effectiveLastModified) < 3 * 60)
            }
            var chatSessions = Array(activeOrJustFinished.prefix(6))
            if chatSessions.isEmpty, let first = sessions.first {
                chatSessions = [first]
            }
            for s in chatSessions.reversed() {
                shownInMainIDs.insert(s.id)
                feedStack.addArrangedSubview(chatMessageRow(for: s))
            }
            if feedStack.arrangedSubviews.isEmpty {
                feedStack.addArrangedSubview(label("小队成员都在休息中…", size: 12, color: .secondaryLabelColor, weight: .regular))
            }
        }

        // Measure natural feed height: fit snugly when short, cap & scroll when long!
        feedStack.layoutSubtreeIfNeeded()
        let naturalH = max(44, feedStack.fittingSize.height)
        scrollHeightConstraint?.constant = min(naturalH, maxFeedHeight)
        outerStack.addArrangedSubview(scrollView)

        // Auto-scroll to latest message at the bottom (natural group chat behavior)
        DispatchQueue.main.async { [weak self] in
            guard let self, let doc = self.scrollView.documentView else { return }
            doc.scroll(NSPoint(x: 0, y: 0))
            // AppKit clipView origin is bottom-left (0 = bottom when non-flipped)
            let maxY = max(0, doc.bounds.height - self.scrollView.contentView.bounds.height)
            self.scrollView.contentView.scroll(to: NSPoint(x: 0, y: 0))
            if doc.isFlipped {
                self.scrollView.contentView.scroll(to: NSPoint(x: 0, y: maxY))
            }
            self.scrollView.reflectScrolledClipView(self.scrollView.contentView)
        }

        // Bottom "休息区" (Resting Area): shown only in Active Only mode (Chat Feed already keeps full history)
        let restingSessions = sessions.filter { !shownInMainIDs.contains($0.id) && !$0.anyBusy && !$0.anyAttention }.prefix(4)
        if panelMode == .activeOnly && !restingSessions.isEmpty {
            let botSep = SubtleSeparator()
            botSep.translatesAutoresizingMaskIntoConstraints = false
            outerStack.addArrangedSubview(botSep)
            botSep.widthAnchor.constraint(equalToConstant: rowWidth).isActive = true
            botSep.heightAnchor.constraint(equalToConstant: 1).isActive = true

            var restViews: [NSView] = [
                label("休息区", size: 9.5, color: NSColor.white.withAlphaComponent(0.36), weight: .medium)
            ]
            for s in restingSessions {
                restViews.append(restingBuddyChip(for: s))
            }
            let rSpacer = NSView()
            rSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
            restViews.append(rSpacer)
            let restRow = NSStackView(views: restViews)
            restRow.orientation = .horizontal
            restRow.alignment = .centerY
            restRow.spacing = 6
            restRow.translatesAutoresizingMaskIntoConstraints = false
            restRow.widthAnchor.constraint(equalToConstant: rowWidth).isActive = true
            outerStack.addArrangedSubview(restRow)
        }

        if isPanelVisible {
            animTimer?.invalidate()
            animTimer = nil
            startAnimTimerIfNeeded()
        }
    }

    private func feedEntryRow(for entry: ChatFeedEntry) -> NSView {
        var s = AgentSession(
            id: entry.sessionID,
            kind: entry.kind,
            title: entry.workspace,
            snippet: entry.replyText,
            model: "",
            lastModified: entry.timestamp
        )
        s.prompt = entry.sessionTitle
        s.isOrca = entry.isOrca
        s.orcaSessionID = entry.orcaSessionID
        s.orcaWorkspaceID = entry.orcaWorkspaceID
        s.orcaBotName = entry.orcaBotName
        return chatMessageRow(for: s)
    }

    private func activateOwnerApp(for s: AgentSession) {
        AppActivation.jumpToSession(s.jumpTarget)
    }

    private func restingBuddyChip(for s: AgentSession) -> NSView {
        let mini = BuddyIconView()
        mini.mood = .sleeping
        mini.variant = variantOverrides[s.id] ?? BuddyArt.variant(for: s.id)
        mini.translatesAutoresizingMaskIntoConstraints = false
        mini.widthAnchor.constraint(equalToConstant: 16).isActive = true
        mini.heightAnchor.constraint(equalToConstant: 16).isActive = true

        let text = label("\(s.kind.rawValue) · \(relative(s.lastModified))", size: 9.5, color: NSColor.white.withAlphaComponent(0.45), weight: .regular)
        text.setContentHuggingPriority(.required, for: .horizontal)
        text.setContentCompressionResistancePriority(.required, for: .horizontal)
        let chipStack = NSStackView(views: [mini, text])
        chipStack.orientation = .horizontal
        chipStack.alignment = .centerY
        chipStack.spacing = 4
        chipStack.edgeInsets = NSEdgeInsets(top: 3, left: 5, bottom: 3, right: 7)
        chipStack.wantsLayer = true
        chipStack.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.055).cgColor
        chipStack.layer?.cornerRadius = 10
        chipStack.setContentHuggingPriority(.required, for: .horizontal)
        chipStack.setContentCompressionResistancePriority(.required, for: .horizontal)
        return chipStack
    }

    /// True group-chat message row: small avatar left, tiny 9.5px sender line ABOVE an auto-width speech bubble.
    private func chatMessageRow(for s: AgentSession) -> NSView {
        let isAttention = s.anyAttention
        let isWorking = s.anyBusy
        let bColor = brandColor(for: s.kind)

        // Left: expressive animated buddy avatar (top-aligned like WeChat/iMessage)
        let icon = BuddyIconView()
        icon.mood = isAttention ? .attention : (isWorking ? .working : .done)
        icon.variant = variantOverrides[s.id] ?? BuddyArt.variant(for: s.id)
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 28).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 28).isActive = true
        icons.append(icon)

        // Tiny 9.5px sender line ABOVE the bubble (Scheme B: Agent + [Workspace pill] + Session Title + · Time)
        let maxBubbleW = rowWidth - 46
        let name = label(s.kind.rawValue, size: 9.5, color: bColor.withAlphaComponent(0.95), weight: .bold)
        name.setContentHuggingPriority(.required, for: .horizontal)
        name.setContentCompressionResistancePriority(.required, for: .horizontal)

        var senderViews: [NSView] = [name]

        if !s.title.isEmpty {
            let wsLbl = label(s.title, size: 9.0, color: NSColor.white.withAlphaComponent(0.62), weight: .medium)
            wsLbl.lineBreakMode = .byTruncatingTail
            wsLbl.translatesAutoresizingMaskIntoConstraints = false
            wsLbl.setContentHuggingPriority(.required, for: .horizontal)
            wsLbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let wsBox = NSView()
            wsBox.wantsLayer = true
            wsBox.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
            wsBox.layer?.cornerRadius = 4
            wsBox.translatesAutoresizingMaskIntoConstraints = false
            wsBox.addSubview(wsLbl)
            NSLayoutConstraint.activate([
                wsLbl.leadingAnchor.constraint(equalTo: wsBox.leadingAnchor, constant: 5),
                wsLbl.trailingAnchor.constraint(equalTo: wsBox.trailingAnchor, constant: -5),
                wsLbl.topAnchor.constraint(equalTo: wsBox.topAnchor, constant: 1),
                wsLbl.bottomAnchor.constraint(equalTo: wsBox.bottomAnchor, constant: -1),
                wsBox.widthAnchor.constraint(lessThanOrEqualToConstant: 140),
            ])
            wsBox.setContentHuggingPriority(.required, for: .horizontal)
            wsBox.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
            senderViews.append(wsBox)
        }

        // Session title (shown when present and distinct from workspace name; auto-omitted for Codex if none)
        let sessionTitle = s.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !sessionTitle.isEmpty && sessionTitle != s.title {
            let titleLbl = label(sessionTitle, size: 9.5, color: NSColor.white.withAlphaComponent(0.74), weight: .medium)
            titleLbl.lineBreakMode = .byTruncatingTail
            titleLbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            senderViews.append(titleLbl)
        }

        let statusSuffix = isAttention ? "等你确认" : (isWorking ? "正在输入" : relative(s.lastModified))
        let timeLbl = label("· \(statusSuffix)", size: 9.5, color: NSColor.white.withAlphaComponent(0.36), weight: .regular)
        timeLbl.setContentHuggingPriority(.required, for: .horizontal)
        timeLbl.setContentCompressionResistancePriority(.required, for: .horizontal)
        senderViews.append(timeLbl)

        let senderLine = NSStackView(views: senderViews)
        senderLine.orientation = .horizontal
        senderLine.alignment = .centerY
        senderLine.spacing = 5
        senderLine.edgeInsets = NSEdgeInsets(top: 0, left: 2, bottom: 0, right: 0)
        senderLine.translatesAutoresizingMaskIntoConstraints = false
        senderLine.widthAnchor.constraint(lessThanOrEqualToConstant: maxBubbleW).isActive = true

        // Auto-width speech bubble with asymmetric top-left tail corner
        let bubble = ChatBubbleView()
        bubble.translatesAutoresizingMaskIntoConstraints = false
        bubble.onClick = { [weak self] in self?.activateOwnerApp(for: s) }
        if isAttention {
            bubble.fillColor = NSColor(red: 1.00, green: 0.72, blue: 0.16, alpha: 0.15)
            bubble.borderColor = NSColor(red: 1.00, green: 0.78, blue: 0.24, alpha: 0.42)
        } else if isWorking {
            bubble.fillColor = bColor.withAlphaComponent(0.13)
            bubble.borderColor = bColor.withAlphaComponent(0.28)
        } else {
            bubble.fillColor = NSColor.white.withAlphaComponent(0.08)
            bubble.borderColor = NSColor.white.withAlphaComponent(0.07)
        }
        if isWorking && !isAttention {
            // Playful 3-dot typing indicator bubble!
            let dots = TypingDotsView()
            dots.tint = bColor
            dots.translatesAutoresizingMaskIntoConstraints = false
            typingViews.append(dots)
            bubble.addSubview(dots)
            NSLayoutConstraint.activate([
                dots.leadingAnchor.constraint(equalTo: bubble.leadingAnchor, constant: 11),
                dots.trailingAnchor.constraint(equalTo: bubble.trailingAnchor, constant: -11),
                dots.topAnchor.constraint(equalTo: bubble.topAnchor, constant: 7),
                dots.bottomAnchor.constraint(equalTo: bubble.bottomAnchor, constant: -7),
            ])
        } else {
            let replyBase = !s.snippet.isEmpty ? s.snippet : (s.prompt.isEmpty ? "已就绪" : s.prompt)
            let displayText = isAttention ? "\(replyBase)  等你确认 →" : replyBase
            let body = NSTextField(wrappingLabelWithString: displayText)
            body.font = roundedFont(size: 11.5, weight: .regular)
            body.textColor = isAttention
                ? NSColor(red: 1.0, green: 0.92, blue: 0.72, alpha: 0.96)
                : NSColor.white.withAlphaComponent(0.90)
            body.maximumNumberOfLines = 2
            body.lineBreakMode = .byTruncatingTail
            body.preferredMaxLayoutWidth = maxBubbleW - 22
            body.translatesAutoresizingMaskIntoConstraints = false
            bubble.addSubview(body)
            NSLayoutConstraint.activate([
                body.leadingAnchor.constraint(equalTo: bubble.leadingAnchor, constant: 11),
                body.trailingAnchor.constraint(equalTo: bubble.trailingAnchor, constant: -11),
                body.topAnchor.constraint(equalTo: bubble.topAnchor, constant: 7),
                body.bottomAnchor.constraint(equalTo: bubble.bottomAnchor, constant: -7),
            ])
        }

        let msgCol = NSStackView(views: [senderLine, bubble])
        msgCol.orientation = .vertical
        msgCol.alignment = .leading
        msgCol.spacing = 3
        msgCol.translatesAutoresizingMaskIntoConstraints = false

        let rowStack = NSStackView(views: [icon, msgCol])
        rowStack.orientation = .horizontal
        rowStack.alignment = .top
        rowStack.spacing = 9
        rowStack.translatesAutoresizingMaskIntoConstraints = false
        rowStack.widthAnchor.constraint(equalToConstant: rowWidth).isActive = true
        return rowStack
    }

    var contentHeight: CGFloat {
        outerStack.layoutSubtreeIfNeeded()
        return outerStack.fittingSize.height
    }

    private func roundedFont(size: CGFloat, weight: NSFont.Weight) -> NSFont {
        let base = NSFont.systemFont(ofSize: size, weight: weight)
        if let desc = base.fontDescriptor.withDesign(.rounded),
           let rounded = NSFont(descriptor: desc, size: size) {
            return rounded
        }
        return base
    }

    private func label(_ text: String, size: CGFloat, color: NSColor, weight: NSFont.Weight) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = roundedFont(size: size, weight: weight)
        l.textColor = color
        l.lineBreakMode = .byTruncatingTail
        l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return l
    }

    private func relative(_ d: Date) -> String {
        let s = Int(Date().timeIntervalSince(d))
        if s < 60 { return "now" }
        if s < 3600 { return "\(s / 60)m" }
        return "\(s / 3600)h"
    }
}

// MARK: - App activation, state machine & shared geometry

enum AppActivation {
    private static let jumpQueue = DispatchQueue(label: "agent-notch.jump", qos: .userInitiated)

    static func candidateBundleIDs(isOrca: Bool, kind: AgentKind) -> [String] {
        if isOrca {
            return ["com.stablyai.orca"]
        }
        switch kind {
        case .antigravity:
            return ["com.google.antigravity", "com.google.antigravity.ide", "com.stablyai.orca", "com.apple.Terminal"]
        case .codex:
            return ["com.openai.codex", "com.openai.chat", "com.stablyai.orca", "com.apple.Terminal"]
        case .grok:
            return ["com.stablyai.orca", "com.apple.Terminal"]
        case .claude:
            return ["com.mitchellh.ghostty", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "com.apple.Terminal", "com.stablyai.orca"]
        case .opencode:
            return ["ai.opencode.desktop", "dev.opencode.app", "com.mitchellh.ghostty", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "com.apple.Terminal", "com.stablyai.orca"]
        }
    }

    static func orcaJumpArguments(for target: SessionJumpTarget) -> [String]? {
        guard target.isOrca else { return nil }
        if !target.orcaBotName.isEmpty && !target.orcaSessionID.isEmpty {
            return ["bot", "chats", "open", target.orcaSessionID, "--bot", target.orcaBotName, "--focus"]
        }
        if !target.orcaWorkspaceID.isEmpty && !target.orcaWorkspaceID.hasPrefix("folder:") {
            return ["worktree", "activate", "--worktree", "id:\(target.orcaWorkspaceID)"]
        }
        return nil
    }

    static func findOrcaCLI() -> String? {
        let candidates = [
            "/Applications/Orca.app/Contents/Resources/bin/orca",
            "/opt/homebrew/bin/orca",
            "/usr/local/bin/orca",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func jumpToSession(_ target: SessionJumpTarget) {
        activateOwnerApp(isOrca: target.isOrca, kind: target.kind)
        guard let args = orcaJumpArguments(for: target),
              let cli = findOrcaCLI() else { return }
        jumpQueue.async {
            _ = ProcessDiscovery().run(cli, args, timeout: 4.0)
            DispatchQueue.main.async {
                activateOwnerApp(isOrca: true, kind: target.kind)
            }
        }
    }

    static func activateOwnerApp(isOrca: Bool, kind: AgentKind) {
        for bid in candidateBundleIDs(isOrca: isOrca, kind: kind) {
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first {
                app.activate()
                return
            }
        }
    }

    static func isOwnerFrontmost(isOrca: Bool, kind: AgentKind) -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier else { return false }
        return candidateBundleIDs(isOrca: isOrca, kind: kind).contains(front)
    }
}

struct DoneSessionInfo: Equatable {
    let kind: AgentKind
    let variant: Int
    let doneAt: Date
}

final class SquadStateMachine {
    struct ToastEvent: Equatable {
        let sessionID: String
        let title: String
        let subtitle: String
        let variant: Int
        let isAttention: Bool
        let isOrca: Bool
        let kind: AgentKind
        let jumpTarget: SessionJumpTarget
    }

    struct UpdateOutput {
        let squad: [ActiveBuddy]
        let variantMap: [String: Int]
        let doneIDs: Set<String>
        let toasts: [ToastEvent]
        let chatFeedChanged: Bool
        let shouldDeepHide: Bool
    }

    var wasBusyIDs = Set<String>()
    var wasAttentionIDs = Set<String>()
    var doneSessions: [String: DoneSessionInfo] = [:]
    var lastActivityAt: Date? = nil
    var chatFeed: [ChatFeedEntry] = []
    var didSeedFeed = false
    var lastToastSignature: [String: String] = [:]
    var autoHideEnabled = true

    func acknowledgeDone() {
        doneSessions.removeAll()
    }

    func shouldShowToast(sessionID: String, isAttention: Bool, subtitle: String, isOwnerFrontmost: Bool) -> Bool {
        if !isAttention && isOwnerFrontmost { return false }
        let sig = "\(isAttention)|\(subtitle)"
        if lastToastSignature[sessionID] == sig { return false }
        lastToastSignature[sessionID] = sig
        return true
    }

    func update(sessions: [AgentSession], now: Date = Date()) -> UpdateOutput {
        var newBusyIDs = Set<String>()
        var newAttentionIDs = Set<String>()
        var seenInSquad = Set<String>()
        var nextSquad: [ActiveBuddy] = []
        var usedVariants = Set<Int>()
        var variantMap: [String: Int] = [:]
        var toasts: [ToastEvent] = []
        var chatFeedChanged = false

        func allocateVariant(for id: String, preferred: Int? = nil) -> Int {
            var v = preferred ?? BuddyArt.variant(for: id)
            if usedVariants.contains(v), let alt = (0..<6).first(where: { !usedVariants.contains($0) }) {
                v = alt
            }
            usedVariants.insert(v)
            variantMap[id] = v
            return v
        }

        // Track most recent activity across all sessions for 30-minute auto-hide
        if let latest = sessions.map(\.effectiveLastModified).max() {
            if let cur = lastActivityAt { lastActivityAt = max(cur, latest) } else { lastActivityAt = latest }
        }

        // 1. Needs Decision / Attention (highest priority!)
        for s in sessions where s.anyAttention && seenInSquad.insert(s.id).inserted {
            newAttentionIDs.insert(s.id)
            newBusyIDs.insert(s.id)
            doneSessions.removeValue(forKey: s.id)
            let v = allocateVariant(for: s.id)
            if nextSquad.count < 6 {
                nextSquad.append(ActiveBuddy(id: s.id, kind: s.kind, variant: v, mood: .attention))
            }
            lastActivityAt = max(lastActivityAt ?? now, now)
            if !wasAttentionIDs.contains(s.id) {
                toasts.append(ToastEvent(
                    sessionID: s.id,
                    title: "\(s.kind.rawValue) 等你决断",
                    subtitle: !s.snippet.isEmpty ? s.snippet : (s.prompt.isEmpty ? "点击切换到应用处理" : s.prompt),
                    variant: v,
                    isAttention: true,
                    isOrca: s.isOrca,
                    kind: s.kind,
                    jumpTarget: s.jumpTarget
                ))
            }
        }

        // 2. Actively Working sessions
        for s in sessions where s.anyBusy && !newAttentionIDs.contains(s.id) && seenInSquad.insert(s.id).inserted {
            newBusyIDs.insert(s.id)
            doneSessions.removeValue(forKey: s.id)
            let v = allocateVariant(for: s.id)
            if nextSquad.count < 6 {
                nextSquad.append(ActiveBuddy(id: s.id, kind: s.kind, variant: v, mood: .working))
            }
            lastActivityAt = max(lastActivityAt ?? now, now)
        }

        // Seed chatFeed once on startup with up to 3 most recent real completed replies
        if !didSeedFeed && !sessions.isEmpty {
            didSeedFeed = true
            let recentFinished = sessions.filter { !$0.anyBusy && !$0.snippet.isEmpty }.prefix(3).reversed()
            for s in recentFinished {
                chatFeed.append(ChatFeedEntry(
                    id: "\(s.id):seed:\(Int(s.effectiveLastModified.timeIntervalSince1970))",
                    sessionID: s.id,
                    kind: s.kind,
                    variant: BuddyArt.variant(for: s.id),
                    workspace: s.title,
                    sessionTitle: s.prompt,
                    replyText: s.snippet,
                    timestamp: s.effectiveLastModified,
                    isOrca: s.isOrca,
                    orcaSessionID: s.orcaSessionID,
                    orcaWorkspaceID: s.orcaWorkspaceID,
                    orcaBotName: s.orcaBotName
                ))
            }
            chatFeedChanged = !recentFinished.isEmpty
        }

        // 3. Sessions that just transitioned from busy -> finished show happy done badge + toast + append to chatFeed
        doneSessions = doneSessions.filter { now.timeIntervalSince($0.value.doneAt) < 30 * 60 }

        let byID = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for oldID in wasBusyIDs.sorted() where !newBusyIDs.contains(oldID) {
            if let s = byID[oldID] {
                let v = BuddyArt.variant(for: oldID)
                doneSessions[oldID] = DoneSessionInfo(kind: s.kind, variant: v, doneAt: now)
                lastActivityAt = max(lastActivityAt ?? now, now)
                let reply = !s.snippet.isEmpty ? s.snippet : (s.prompt.isEmpty ? "已完成本轮回复" : s.prompt)
                let lastSame = chatFeed.last.map { $0.sessionID == s.id && $0.replyText == reply } ?? false
                if !lastSame {
                    chatFeed.append(ChatFeedEntry(
                        id: "\(s.id):\(Int(now.timeIntervalSince1970 * 1000))",
                        sessionID: s.id,
                        kind: s.kind,
                        variant: v,
                        workspace: s.title,
                        sessionTitle: s.prompt,
                        replyText: reply,
                        timestamp: now,
                        isOrca: s.isOrca,
                        orcaSessionID: s.orcaSessionID,
                        orcaWorkspaceID: s.orcaWorkspaceID,
                        orcaBotName: s.orcaBotName
                    ))
                    if chatFeed.count > 30 {
                        chatFeed.removeFirst(chatFeed.count - 30)
                    }
                    chatFeedChanged = true
                }
                toasts.append(ToastEvent(
                    sessionID: oldID,
                    title: "\(s.kind.rawValue) 已完成回复",
                    subtitle: !s.snippet.isEmpty ? s.snippet : (s.prompt.isEmpty ? "点击切换到应用查看" : s.prompt),
                    variant: v,
                    isAttention: false,
                    isOrca: s.isOrca,
                    kind: s.kind,
                    jumpTarget: s.jumpTarget
                ))
            }
        }

        // Deterministic ordering of done buddies: newest doneAt first, then lexicographical ID tie-break
        let sortedDone = doneSessions.sorted {
            if $0.value.doneAt != $1.value.doneAt { return $0.value.doneAt > $1.value.doneAt }
            return $0.key < $1.key
        }
        var shownDoneIDs = Set<String>()
        for (id, info) in sortedDone {
            guard seenInSquad.insert(id).inserted else { continue }
            if nextSquad.count >= 6 { break }
            let v = allocateVariant(for: id, preferred: info.variant)
            nextSquad.append(ActiveBuddy(id: id, kind: info.kind, variant: v, mood: .done))
            shownDoneIDs.insert(id)
        }

        wasBusyIDs = newBusyIDs
        wasAttentionIDs = newAttentionIDs

        let idleSeconds = lastActivityAt.map { now.timeIntervalSince($0) } ?? .infinity
        let shouldDeepHide = autoHideEnabled && nextSquad.isEmpty && idleSeconds > 30 * 60

        return UpdateOutput(
            squad: nextSquad,
            variantMap: variantMap,
            doneIDs: shownDoneIDs,
            toasts: toasts,
            chatFeedChanged: chatFeedChanged,
            shouldDeepHide: shouldDeepHide
        )
    }
}

// MARK: - Placement & Notch window content

enum PlacementMode: String {
    case leftEdge = "leftEdge"
    case rightEdge = "rightEdge"
    case notch = "notch"
    case floating = "floating"
}

enum LayoutGeometry {
    static func indicatorRect(
        placement: PlacementMode,
        squadCount: Int,
        screenFrame s: NSRect,
        notchWidth: CGFloat,
        barHeight: CGFloat,
        floatingOrigin: CGPoint?
    ) -> NSRect {
        let count = max(1, min(6, squadCount))
        switch placement {
        case .notch:
            let wingW = CGFloat(count) * 26 + 14
            let totalW = notchWidth + wingW * 2
            return NSRect(x: s.midX - totalW / 2, y: s.maxY - barHeight, width: totalW, height: barHeight)
        case .leftEdge:
            let w: CGFloat = 46
            let h = CGFloat(count) * 34 + 24
            return NSRect(x: s.minX, y: s.midY - h / 2, width: w, height: h)
        case .rightEdge:
            let w: CGFloat = 46
            let h = CGFloat(count) * 34 + 24
            return NSRect(x: s.maxX - w, y: s.midY - h / 2, width: w, height: h)
        case .floating:
            let w = CGFloat(count) * 28 + 18
            let h: CGFloat = 38
            let def = CGPoint(x: s.maxX - w - 28, y: s.minY + 90)
            let orig = floatingOrigin ?? def
            let clampedX = max(s.minX + 8, min(s.maxX - w - 8, orig.x))
            let clampedY = max(s.minY + 8, min(s.maxY - h - barHeight - 8, orig.y))
            return NSRect(x: clampedX, y: clampedY, width: w, height: h)
        }
    }

    static func buddyRects(
        placement: PlacementMode,
        count: Int,
        bounds: CGRect,
        edgeReveal: CGFloat
    ) -> [CGRect] {
        let isVertical = (placement == .leftEdge || placement == .rightEdge)
        let n = min(6, max(0, count))
        if isVertical {
            let margin: CGFloat = 4 * edgeReveal
            if n == 0 {
                let idleSize: CGFloat = 26
                let idleHidden = idleSize * 0.34 * (1.0 - edgeReveal)
                let ix = (placement == .leftEdge)
                    ? (idleSize / 2 - idleHidden + margin)
                    : (bounds.width - idleSize / 2 + idleHidden - margin)
                return [CGRect(x: ix - idleSize / 2, y: bounds.midY - idleSize / 2, width: idleSize, height: idleSize)]
            }
            let size: CGFloat = 28
            let gap: CGFloat = 6
            let hiddenOffset = size * 0.34 * (1.0 - edgeReveal)
            let centerX = (placement == .leftEdge)
                ? (size / 2 - hiddenOffset + margin)
                : (bounds.width - size / 2 + hiddenOffset - margin)
            let totalH = CGFloat(n) * size + CGFloat(n - 1) * gap
            var y = bounds.midY + totalH / 2 - size
            var rects: [CGRect] = []
            for _ in 0..<n {
                rects.append(CGRect(x: centerX - size / 2, y: y, width: size, height: size))
                y -= (size + gap)
            }
            return rects
        }

        if placement == .notch {
            let size: CGFloat = 22
            let gap: CGFloat = 4
            let drawCount = max(1, n)
            var x = bounds.minX + 8
            var rects: [CGRect] = []
            for _ in 0..<drawCount {
                rects.append(CGRect(x: x, y: bounds.midY - size / 2 - 1, width: size, height: size))
                x += (size + gap)
            }
            return rects
        }

        // Floating horizontal pill
        if n == 0 {
            let idleSize: CGFloat = 21
            return [CGRect(x: bounds.midX - idleSize / 2, y: bounds.midY - idleSize / 2, width: idleSize, height: idleSize)]
        }
        let size: CGFloat = 23
        let gap: CGFloat = 4
        let totalW = CGFloat(n) * size + CGFloat(n - 1) * gap
        var x = bounds.midX - totalW / 2
        var rects: [CGRect] = []
        for _ in 0..<n {
            rects.append(CGRect(x: x, y: bounds.midY - size / 2, width: size, height: size))
            x += (size + gap)
        }
        return rects
    }

    static func expandedPanelRect(
        placement: PlacementMode,
        indicatorRect ind: NSRect,
        screenFrame s: NSRect,
        barHeight: CGFloat,
        contentHeight: CGFloat,
        expandedWidth w: CGFloat
    ) -> NSRect {
        let h = 8 + max(64, contentHeight) + 12
        let maxY = max(s.minY + 12, s.maxY - barHeight - h - 12)
        switch placement {
        case .notch:
            let x = max(s.minX + 12, min(s.maxX - w - 12, s.midX - w / 2))
            let y = max(s.minY + 12, ind.minY - h - 6)
            return NSRect(x: x, y: y, width: w, height: h)
        case .leftEdge:
            let x = max(s.minX + 12, min(s.maxX - w - 12, ind.maxX + 8))
            let y = max(s.minY + 12, min(maxY, ind.midY - h / 2))
            return NSRect(x: x, y: y, width: w, height: h)
        case .rightEdge:
            let x = max(s.minX + 12, min(s.maxX - w - 12, ind.minX - w - 8))
            let y = max(s.minY + 12, min(maxY, ind.midY - h / 2))
            return NSRect(x: x, y: y, width: w, height: h)
        case .floating:
            let x = max(s.minX + 12, min(s.maxX - w - 12, ind.midX - w / 2))
            let aboveY = ind.maxY + 8
            let belowY = ind.minY - h - 8
            let y = (belowY >= s.minY + 12) ? belowY : max(s.minY + 12, min(maxY, aboveY))
            return NSRect(x: x, y: y, width: w, height: h)
        }
    }

    static func toastRect(
        placement: PlacementMode,
        indicatorRect ind: NSRect,
        screenFrame s: NSRect,
        size: NSSize = NSSize(width: 264, height: 48)
    ) -> NSRect {
        let w = size.width, h = size.height
        let x: CGFloat
        let y: CGFloat
        switch placement {
        case .leftEdge:
            x = ind.maxX + 10
            y = ind.midY - h / 2
        case .rightEdge:
            x = ind.minX - w - 10
            y = ind.midY - h / 2
        case .notch:
            x = s.midX - w / 2
            y = ind.minY - h - 8
        case .floating:
            x = ind.midX - w / 2
            y = (ind.minY - h - 8 >= s.minY + 12) ? (ind.minY - h - 8) : (ind.maxY + 8)
        }
        let clampedX = max(s.minX + 12, min(s.maxX - w - 12, x))
        let clampedY = max(s.minY + 12, min(s.maxY - h - 12, y))
        return NSRect(x: clampedX, y: clampedY, width: w, height: h)
    }
}

enum AgentGlyphState { case inactive, running, done }

final class IndicatorView: NSView {
    var squad: [ActiveBuddy] = [] { didSet { needsDisplay = true } }
    var placement: PlacementMode = .notch { didSet { needsDisplay = true } }
    var t: CGFloat = 0 { didSet { needsDisplay = true } }
    /// 0.0 = peeking 2/3 from screen edge, 1.0 = smoothly slid out to full body on hover
    var edgeReveal: CGFloat = 0 { didSet { needsDisplay = true } }
    var onDragMoved: ((CGPoint) -> Void)?
    var onDragEnded: (() -> Void)?
    var onClick: (() -> Void)?

    private var dragStartScreen: CGPoint?
    private var windowStartOrigin: CGPoint?
    private var didDrag = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard placement == .floating, let win = window else { return }
        dragStartScreen = NSEvent.mouseLocation
        windowStartOrigin = win.frame.origin
        didDrag = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard placement == .floating, let start = dragStartScreen, let orig = windowStartOrigin else { return }
        let cur = NSEvent.mouseLocation
        let dx = cur.x - start.x
        let dy = cur.y - start.y
        if hypot(dx, dy) > 3 { didDrag = true }
        if didDrag {
            onDragMoved?(CGPoint(x: orig.x + dx, y: orig.y + dy))
        }
    }

    override func mouseUp(with event: NSEvent) {
        if didDrag {
            didDrag = false
            onDragEnded?()
        } else {
            onClick?()
        }
        dragStartScreen = nil
        windowStartOrigin = nil
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let items = Array(squad.prefix(6))
        let isVertical = (placement == .leftEdge || placement == .rightEdge)
        let rects = LayoutGeometry.buddyRects(placement: placement, count: items.count, bounds: bounds, edgeReveal: edgeReveal)

        if isVertical {
            if items.isEmpty {
                BuddyArt.draw(ctx, variant: 0, in: rects[0], mood: .sleeping, t: t)
                return
            }
            for (buddy, rect) in zip(items, rects) {
                BuddyArt.draw(ctx, variant: buddy.variant, in: rect, mood: buddy.mood, t: t)
            }
            return
        }

        // Notch mode: seamless pure-black notch wing extension matching MacBook hardware notch!
        if placement == .notch {
            let b = bounds
            let r: CGFloat = 10
            let path = NSBezierPath()
            path.move(to: NSPoint(x: b.minX, y: b.maxY))
            path.line(to: NSPoint(x: b.minX, y: b.minY + r))
            path.appendArc(withCenter: NSPoint(x: b.minX + r, y: b.minY + r), radius: r, startAngle: 180, endAngle: 270, clockwise: false)
            path.line(to: NSPoint(x: b.maxX - r, y: b.minY))
            path.appendArc(withCenter: NSPoint(x: b.maxX - r, y: b.minY + r), radius: r, startAngle: 270, endAngle: 0, clockwise: false)
            path.line(to: NSPoint(x: b.maxX, y: b.maxY))
            path.close()
            NSColor.black.setFill()
            path.fill()

            if items.isEmpty {
                BuddyArt.draw(ctx, variant: 0, in: rects[0], mood: .sleeping, t: t)
            } else {
                for (buddy, rect) in zip(items, rects) {
                    BuddyArt.draw(ctx, variant: buddy.variant, in: rect, mood: buddy.mood, t: t)
                }
            }
            return
        }

        // Draw sleek translucent pill backdrop for floating mode
        let pillRect = bounds.insetBy(dx: 1, dy: 1)
        let radius: CGFloat = min(pillRect.width, pillRect.height) / 2
        let pill = CGPath(roundedRect: pillRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        ctx.saveGState()
        ctx.setFillColor(NSColor(red: 0.08, green: 0.09, blue: 0.12, alpha: 0.88).cgColor)
        ctx.addPath(pill)
        ctx.fillPath()
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.14).cgColor)
        ctx.setLineWidth(1.0)
        ctx.addPath(pill)
        ctx.strokePath()
        ctx.restoreGState()

        if items.isEmpty {
            BuddyArt.draw(ctx, variant: 0, in: rects[0], mood: .sleeping, t: t)
            return
        }
        for (buddy, rect) in zip(items, rects) {
            BuddyArt.draw(ctx, variant: buddy.variant, in: rect, mood: buddy.mood, t: t)
        }
    }
}

final class NotchView: NSView {
    var expanded = false { didSet { needsDisplay = true } }
    var placement: PlacementMode = .notch { didSet { needsDisplay = true } }
    var barHeight: CGFloat = 32
    var onCollapse: (() -> Void)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { }
    override func mouseUp(with event: NSEvent) { onCollapse?() }
    override func rightMouseUp(with event: NSEvent) {
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Quit Orca Agent Notch", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    override func draw(_ dirtyRect: NSRect) {
        let b = bounds
        if expanded {
            let r: CGFloat = 16
            let card = b.insetBy(dx: 0.5, dy: 0.5)
            let path = NSBezierPath(roundedRect: card, xRadius: r, yRadius: r)
            NSColor(red: 0.07, green: 0.08, blue: 0.11, alpha: 0.96).setFill()
            path.fill()
            NSColor.white.withAlphaComponent(0.12).setStroke()
            path.lineWidth = 1
            path.stroke()
        }
    }
}

// MARK: - Lightweight Toast Bubble

final class ToastBubbleView: NSView {
    var titleText: String = "" { didSet { needsDisplay = true } }
    var subtitleText: String = "" { didSet { needsDisplay = true } }
    var isAttention: Bool = false { didSet { needsDisplay = true } }
    var variant: Int = 0 { didSet { needsDisplay = true } }
    var onClick: (() -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { onClick?() }
    override func mouseUp(with event: NSEvent) { }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let card = bounds.insetBy(dx: 1, dy: 1)
        let path = NSBezierPath(roundedRect: card, xRadius: 14, yRadius: 14)
        NSColor(red: 0.07, green: 0.08, blue: 0.11, alpha: 0.95).setFill()
        path.fill()
        let borderColor = isAttention
            ? NSColor(red: 1.00, green: 0.76, blue: 0.24, alpha: 0.55)
            : NSColor(red: 0.22, green: 0.86, blue: 0.54, alpha: 0.45)
        borderColor.setStroke()
        path.lineWidth = 1.2
        path.stroke()

        let iconRect = CGRect(x: 10, y: bounds.midY - 12, width: 24, height: 24)
        BuddyArt.draw(ctx, variant: variant, in: iconRect, mood: isAttention ? .attention : .done, t: 0)

        let titleFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let subFont = NSFont.systemFont(ofSize: 10.5, weight: .regular)
        let titleColor = isAttention
            ? NSColor(red: 1.00, green: 0.88, blue: 0.48, alpha: 1)
            : NSColor(red: 0.46, green: 0.94, blue: 0.68, alpha: 1)
        let subColor = NSColor.white.withAlphaComponent(0.75)

        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail

        let textX: CGFloat = 40
        let textW = bounds.width - textX - 12
        if subtitleText.isEmpty {
            let tAttr: [NSAttributedString.Key: Any] = [.font: titleFont, .foregroundColor: titleColor, .paragraphStyle: para]
            NSString(string: titleText).draw(in: NSRect(x: textX, y: bounds.midY - 8, width: textW, height: 18), withAttributes: tAttr)
        } else {
            let tAttr: [NSAttributedString.Key: Any] = [.font: titleFont, .foregroundColor: titleColor, .paragraphStyle: para]
            let sAttr: [NSAttributedString.Key: Any] = [.font: subFont, .foregroundColor: subColor, .paragraphStyle: para]
            NSString(string: titleText).draw(in: NSRect(x: textX, y: bounds.midY + 1, width: textW, height: 16), withAttributes: tAttr)
            NSString(string: subtitleText).draw(in: NSRect(x: textX, y: bounds.midY - 14, width: textW, height: 15), withAttributes: sAttr)
        }
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow!
    private var indicatorWindow: NSWindow!
    private var toastWindow: NSWindow!
    private let toastView = ToastBubbleView()
    private var toastDismissWork: DispatchWorkItem?
    private var toastHideAt: TimeInterval? = nil
    private var lastToastTarget: SessionJumpTarget? = nil
    private let notchView = NotchView()
    private let indicatorView = IndicatorView()
    private let scanner = SessionScanner()
    private let discovery = ProcessDiscovery()
    private let scanQueue = DispatchQueue(label: "agent-notch.scan", qos: .utility)
    private let scanLock = NSLock()
    private var isScanning = false
    private var pendingScan = false
    private var pendingIncludeProcesses = false
    private var missCounts: [String: Int] = [:]
    private let listController = SessionListController()
    private var statusItem: NSStatusItem?
    private var placementMenuItems: [PlacementMode: NSMenuItem] = [:]
    private var panelModeMenuItems: [PanelMode: NSMenuItem] = [:]
    private var hoverMenuItem: NSMenuItem?
    private var soundMenuItem: NSMenuItem?
    private var autoHideMenuItem: NSMenuItem?

    private let stateMachine = SquadStateMachine()

    private var tickTimer: Timer?
    private var tickInterval: TimeInterval = 0.20
    private var orcaWatcher: DispatchSourceFileSystemObject?
    private var orcaWatchFD: Int32 = -1
    private var orcaDebounceWork: DispatchWorkItem?
    private var openCodeWatcher: DispatchSourceFileSystemObject?
    private var openCodeDebounceWork: DispatchWorkItem?
    private var botItemsWatcher: DispatchSourceFileSystemObject?
    private var botItemsDebounceWork: DispatchWorkItem?
    private var cachedLive: Set<String> = []
    private var cachedCwdCounts: [String: Int] = [:]
    private var cachedOpenCodeAlive = false

    private var frame = 0
    private var squad: [ActiveBuddy] = []
    private var isDeepHidden = false

    private var expanded = false
    private var hoverEnterAt: TimeInterval? = nil
    private var hoverExitAt: TimeInterval? = nil
    private var isDragging = false

    private var placement: PlacementMode {
        didSet {
            UserDefaults.standard.set(placement.rawValue, forKey: "placementMode")
            applyPlacement()
        }
    }
    private var panelMode: PanelMode {
        didSet {
            UserDefaults.standard.set(panelMode.rawValue, forKey: "panelMode")
            listController.panelMode = panelMode
            for (m, item) in panelModeMenuItems { item.state = (m == panelMode) ? .on : .off }
            if expanded {
                window.setFrame(expandedFrame(), display: true)
            }
        }
    }
    private var hoverEnabled: Bool {
        didSet {
            UserDefaults.standard.set(hoverEnabled, forKey: "hoverEnabled")
            hoverMenuItem?.state = hoverEnabled ? .on : .off
        }
    }
    private var soundEnabled: Bool {
        didSet {
            UserDefaults.standard.set(soundEnabled, forKey: "soundEnabled")
            soundMenuItem?.state = soundEnabled ? .on : .off
        }
    }
    private var autoHideEnabled: Bool {
        didSet {
            UserDefaults.standard.set(autoHideEnabled, forKey: "autoHideEnabled")
            stateMachine.autoHideEnabled = autoHideEnabled
            autoHideMenuItem?.state = autoHideEnabled ? .on : .off
            updateVisibilityForInactivity()
        }
    }
    private var floatingOrigin: CGPoint? {
        didSet {
            if let pt = floatingOrigin {
                UserDefaults.standard.set(Double(pt.x), forKey: "floatingX")
                UserDefaults.standard.set(Double(pt.y), forKey: "floatingY")
            }
        }
    }

    override init() {
        let savedMode = UserDefaults.standard.string(forKey: "placementMode").flatMap(PlacementMode.init(rawValue:))
        self.placement = savedMode ?? .leftEdge
        let savedPanel = UserDefaults.standard.string(forKey: "panelMode").flatMap(PanelMode.init(rawValue:))
        self.panelMode = savedPanel ?? .activeOnly
        self.hoverEnabled = (UserDefaults.standard.object(forKey: "hoverEnabled") as? Bool) ?? true
        self.soundEnabled = (UserDefaults.standard.object(forKey: "soundEnabled") as? Bool) ?? true
        self.autoHideEnabled = (UserDefaults.standard.object(forKey: "autoHideEnabled") as? Bool) ?? true
        self.stateMachine.autoHideEnabled = self.autoHideEnabled
        if UserDefaults.standard.object(forKey: "floatingX") != nil {
            self.floatingOrigin = CGPoint(
                x: UserDefaults.standard.double(forKey: "floatingX"),
                y: UserDefaults.standard.double(forKey: "floatingY")
            )
        }
        super.init()
    }

    // Geometry
    private var screen: NSScreen { NSScreen.screens.first { $0.frame.origin == .zero } ?? NSScreen.main! }
    private var notchWidth: CGFloat {
        let s = screen
        if #available(macOS 12.0, *), s.safeAreaInsets.top > 0,
           let left = s.auxiliaryTopLeftArea, let right = s.auxiliaryTopRightArea {
            return s.frame.width - left.width - right.width
        }
        return 180
    }
    private var barHeight: CGFloat {
        if #available(macOS 12.0, *), screen.safeAreaInsets.top > 0 { return screen.safeAreaInsets.top }
        return 30
    }
    private let expandedWidth: CGFloat = 468

    private var indicatorScreenRect: NSRect {
        LayoutGeometry.indicatorRect(
            placement: placement,
            squadCount: squad.count,
            screenFrame: screen.frame,
            notchWidth: notchWidth,
            barHeight: barHeight,
            floatingOrigin: floatingOrigin
        )
    }

    private var hoverTriggerRect: NSRect {
        indicatorScreenRect.insetBy(dx: -4, dy: -4)
    }

    private func collapsedFrame() -> NSRect {
        let s = screen.frame
        return NSRect(x: s.minX, y: s.maxY - barHeight, width: 1, height: 1)
    }

    private func expandedFrame() -> NSRect {
        LayoutGeometry.expandedPanelRect(
            placement: placement,
            indicatorRect: indicatorScreenRect,
            screenFrame: screen.frame,
            barHeight: barHeight,
            contentHeight: listController.contentHeight,
            expandedWidth: expandedWidth
        )
    }

    private func repositionWindows() {
        notchView.barHeight = barHeight
        let r = indicatorScreenRect
        if !isDeepHidden {
            indicatorWindow.setFrame(r, display: true)
            indicatorView.needsDisplay = true
        }
        if expanded {
            window.setFrame(expandedFrame(), display: true)
        } else if !animating {
            window.setFrame(collapsedFrame(), display: true)
        }
    }

    private func applyPlacement() {
        isDragging = false
        setExpanded(false)
        notchView.placement = placement
        indicatorView.placement = placement
        indicatorWindow.ignoresMouseEvents = (placement != .floating)
        let r = indicatorScreenRect
        indicatorWindow.setFrame(r, display: true)
        indicatorView.needsDisplay = true
        updateVisibilityForInactivity()
        if !isDeepHidden {
            indicatorWindow.orderFrontRegardless()
        }
        for (mode, item) in placementMenuItems {
            item.state = (mode == placement) ? .on : .off
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        window = NSWindow(contentRect: collapsedFrame(), styleMask: .borderless, backing: .buffered, defer: false)
        window.animationBehavior = .none
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.level = .statusBar
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        window.ignoresMouseEvents = true
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = notchView
        notchView.wantsLayer = true
        notchView.barHeight = barHeight
        notchView.placement = placement

        indicatorWindow = NSPanel(contentRect: indicatorScreenRect,
                                  styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        indicatorWindow.animationBehavior = .none
        indicatorWindow.isOpaque = false
        indicatorWindow.backgroundColor = .clear
        indicatorWindow.hasShadow = false
        indicatorWindow.level = .statusBar
        indicatorWindow.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        indicatorWindow.ignoresMouseEvents = (placement != .floating)
        indicatorView.autoresizingMask = [.width, .height]
        indicatorWindow.contentView = indicatorView
        indicatorView.placement = placement

        // Lightweight non-blocking toast notification window (auto-dismisses after 3s, never sticks)
        toastWindow = NSPanel(contentRect: NSRect(x: -10000, y: -10000, width: 1, height: 1),
                              styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        toastWindow.animationBehavior = .none
        toastWindow.isOpaque = false
        toastWindow.backgroundColor = .clear
        toastWindow.hasShadow = true
        toastWindow.level = .statusBar
        toastWindow.alphaValue = 0
        toastWindow.ignoresMouseEvents = true
        toastWindow.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        toastWindow.contentView = toastView
        toastView.onClick = { [weak self] in
            self?.activateToastTarget()
        }

        indicatorView.onDragMoved = { [weak self] newOrigin in
            guard let self else { return }
            self.isDragging = true
            self.setExpanded(false)
            self.floatingOrigin = newOrigin
            self.indicatorWindow.setFrame(self.indicatorScreenRect, display: true)
        }
        indicatorView.onDragEnded = { [weak self] in
            self?.isDragging = false
        }
        indicatorView.onClick = { [weak self] in
            guard let self else { return }
            self.setExpanded(!self.expanded)
        }

        listController.panelMode = panelMode
        listController.onLayoutChange = { [weak self] in
            guard let self, self.expanded else { return }
            self.window.setFrame(self.expandedFrame(), display: true)
        }
        notchView.onCollapse = { [weak self] in
            guard let self, self.expanded else { return }
            self.setExpanded(false)
        }

        var lastToggle = ProcessInfo.processInfo.systemUptime
        NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] _ in
            guard let self else { return }
            let loc = NSEvent.mouseLocation
            let now = ProcessInfo.processInfo.systemUptime
            if self.toastWindow.isVisible, self.toastWindow.frame.contains(loc) {
                self.activateToastTarget()
                return
            }
            if !self.expanded {
                if self.placement != .floating,
                   self.indicatorScreenRect.insetBy(dx: -2, dy: 0).contains(loc),
                   now - lastToggle > 0.15 {
                    lastToggle = now
                    self.setExpanded(true)
                }
            } else if !self.window.frame.contains(loc) && !self.indicatorScreenRect.contains(loc) {
                self.setExpanded(false)
            }
        }
        window.orderFrontRegardless()
        indicatorWindow.orderFrontRegardless()

        // Clean native macOS monochrome template icon (auto white on dark menu bar, black on light)
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let img = NSImage(systemSymbolName: "pawprint.fill", accessibilityDescription: "Orca Agent Notch") {
            let cfg = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .medium)
            let styled = img.withSymbolConfiguration(cfg) ?? img
            styled.isTemplate = true
            item.button?.image = styled
            item.button?.imagePosition = .imageOnly
        } else {
            item.button?.title = "●"
        }
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "展开 / 收起面板", action: #selector(togglePanelFromMenu), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "切换到 Orca", action: #selector(focusOrca), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())

        let header = NSMenuItem(title: "小人显示位置", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        let modes: [(PlacementMode, String)] = [
            (.leftEdge, "屏幕左侧边缘 · 贴边探头 (推荐)"),
            (.rightEdge, "屏幕右侧边缘 · 贴边探头"),
            (.notch, "刘海黑翼融合 (Peeko 同款)"),
            (.floating, "自由悬浮 · 可直接拖动"),
        ]
        for (mode, title) in modes {
            let mi = NSMenuItem(title: title, action: #selector(selectPlacement(_:)), keyEquivalent: "")
            mi.representedObject = mode.rawValue
            mi.state = (mode == placement) ? .on : .off
            menu.addItem(mi)
            placementMenuItems[mode] = mi
        }
        menu.addItem(NSMenuItem(title: "重置悬浮位置", action: #selector(resetFloating), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())

        let pmHeader = NSMenuItem(title: "看板内容模式", action: nil, keyEquivalent: "")
        pmHeader.isEnabled = false
        menu.addItem(pmHeader)
        let pModes: [(PanelMode, String)] = [
            (.activeOnly, "仅当前活跃 (简洁)"),
            (.chatFeed, "群聊留痕 (每次交付留一句)"),
        ]
        for (m, title) in pModes {
            let mi = NSMenuItem(title: title, action: #selector(selectPanelMode(_:)), keyEquivalent: "")
            mi.representedObject = m.rawValue
            mi.state = (m == panelMode) ? .on : .off
            menu.addItem(mi)
            panelModeMenuItems[m] = mi
        }
        menu.addItem(NSMenuItem(title: "清空群聊留痕", action: #selector(clearChatFeed), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())

        let hov = NSMenuItem(title: "鼠标移入自动展开面板", action: #selector(toggleHover), keyEquivalent: "")
        hov.state = hoverEnabled ? .on : .off
        menu.addItem(hov)
        self.hoverMenuItem = hov

        let snd = NSMenuItem(title: "完成 / 等决断提示音", action: #selector(toggleSound), keyEquivalent: "")
        snd.state = soundEnabled ? .on : .off
        menu.addItem(snd)
        self.soundMenuItem = snd

        let ah = NSMenuItem(title: "30 分钟无活动自动隐藏小人", action: #selector(toggleAutoHide), keyEquivalent: "")
        ah.state = autoHideEnabled ? .on : .off
        menu.addItem(ah)
        self.autoHideMenuItem = ah

        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "退出 Orca Agent Notch", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        item.menu = menu
        self.statusItem = item

        // Revisiting Orca or the terminal acknowledges finished agents — green check clears
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let self,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let ackApps = [
                "com.stablyai.orca",
                "com.openai.codex", "com.openai.chat",
                "com.google.antigravity", "com.google.antigravity.ide",
                "ai.opencode.desktop", "dev.opencode.app",
                "com.mitchellh.ghostty", "com.apple.Terminal", "com.googlecode.iterm2",
                "net.kovidgoyal.kitty", "dev.warp.Warp-Stable", "io.alacritty"
            ]
            if ackApps.contains(app.bundleIdentifier ?? "") {
                self.hideToast()
                if !self.stateMachine.doneSessions.isEmpty {
                    self.stateMachine.acknowledgeDone()
                    self.rebuildSquad(from: self.listController.sessions)
                }
            }
        }

        // Refresh kqueue WAL watchers & rescan after Mac wakes from sleep
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.startOrcaWatcher()
            self?.startOpenCodeWatcher()
            self?.startBotItemsWatcher()
            self?.rescan(includeProcesses: true)
        }

        // Reposition windows on monitor attach/detach or resolution change
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.repositionWindows()
        }

        let sig = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        sig.setEventHandler { [weak self] in
            guard let self else { return }
            self.setExpanded(!self.expanded)
        }
        sig.resume()
        signal(SIGUSR1, SIG_IGN)
        self.sigSource = sig

        setTickInterval(0.20)
        startOrcaWatcher()
        startOpenCodeWatcher()
        startBotItemsWatcher()
        rescan(includeProcesses: true)
        // Low-frequency 8s fallback poll for CLI/desktop agents; Orca itself is event-driven via kqueue!
        Timer.scheduledTimer(withTimeInterval: 8.0, repeats: true) { [weak self] _ in
            self?.rescan(includeProcesses: true)
        }
    }

    private func setTickInterval(_ interval: TimeInterval) {
        if abs(tickInterval - interval) < 0.001, tickTimer != nil { return }
        tickInterval = interval
        tickTimer?.invalidate()
        tickTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.tick()
        }
    }

    /// Watches Orca's SQLite WAL file via macOS kqueue so Orca state changes wake us immediately with zero polling.
    private func startOrcaWatcher() {
        stopOrcaWatcher()
        let base = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/orca")
        let walPath = base.appendingPathComponent("agent-session-domain.db-wal").path
        let dbPath = base.appendingPathComponent("agent-session-domain.db").path
        let targetPath = FileManager.default.fileExists(atPath: walPath) ? walPath : dbPath
        let fd = open(targetPath, O_EVTONLY)
        guard fd >= 0 else { return }
        orcaWatchFD = fd
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .attrib, .rename, .delete],
            queue: scanQueue
        )
        src.setEventHandler { [weak self] in
            guard let self else { return }
            let flags = src.data
            if flags.contains(.rename) || flags.contains(.delete) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    self?.startOrcaWatcher()
                }
            }
            self.orcaDebounceWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.rescan(includeProcesses: false)
            }
            self.orcaDebounceWork = work
            self.scanQueue.asyncAfter(deadline: .now() + 0.25, execute: work)
        }
        src.setCancelHandler { [fd] in close(fd) }
        src.resume()
        orcaWatcher = src
    }

    private func stopOrcaWatcher() {
        orcaWatcher?.cancel()
        orcaWatcher = nil
        orcaWatchFD = -1
    }

    /// Watches OpenCode's SQLite WAL file via macOS kqueue for immediate updates without polling.
    private func startOpenCodeWatcher() {
        stopOpenCodeWatcher()
        let base = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/opencode")
        let walPath = base.appendingPathComponent("opencode.db-wal").path
        let dbPath = base.appendingPathComponent("opencode.db").path
        let targetPath = FileManager.default.fileExists(atPath: walPath) ? walPath : dbPath
        let fd = open(targetPath, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .attrib, .rename, .delete],
            queue: scanQueue
        )
        src.setEventHandler { [weak self] in
            guard let self else { return }
            let flags = src.data
            if flags.contains(.rename) || flags.contains(.delete) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    self?.startOpenCodeWatcher()
                }
            }
            self.openCodeDebounceWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.rescan(includeProcesses: false)
            }
            self.openCodeDebounceWork = work
            self.scanQueue.asyncAfter(deadline: .now() + 0.25, execute: work)
        }
        src.setCancelHandler { [fd] in close(fd) }
        src.resume()
        openCodeWatcher = src
    }

    private func stopOpenCodeWatcher() {
        openCodeWatcher?.cancel()
        openCodeWatcher = nil
    }

    /// Watches Orca's bot-items SQLite WAL file via macOS kqueue for immediate needs_you alerts.
    private func startBotItemsWatcher() {
        stopBotItemsWatcher()
        let base = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/orca")
        let walPath = base.appendingPathComponent("bot-items.sqlite-wal").path
        let dbPath = base.appendingPathComponent("bot-items.sqlite").path
        let targetPath = FileManager.default.fileExists(atPath: walPath) ? walPath : dbPath
        let fd = open(targetPath, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .attrib, .rename, .delete],
            queue: scanQueue
        )
        src.setEventHandler { [weak self] in
            guard let self else { return }
            let flags = src.data
            if flags.contains(.rename) || flags.contains(.delete) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    self?.startBotItemsWatcher()
                }
            }
            self.botItemsDebounceWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.rescan(includeProcesses: false)
            }
            self.botItemsDebounceWork = work
            self.scanQueue.asyncAfter(deadline: .now() + 0.25, execute: work)
        }
        src.setCancelHandler { [fd] in close(fd) }
        src.resume()
        botItemsWatcher = src
    }

    private func stopBotItemsWatcher() {
        botItemsWatcher?.cancel()
        botItemsWatcher = nil
    }

    @objc private func selectPlacement(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = PlacementMode(rawValue: raw) else { return }
        placement = mode
    }

    @objc private func selectPanelMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = PanelMode(rawValue: raw) else { return }
        panelMode = mode
    }

    @objc private func clearChatFeed() {
        stateMachine.chatFeed.removeAll()
        listController.chatFeed = []
    }

    @objc private func resetFloating() {
        isDragging = false
        floatingOrigin = nil
        placement = .floating
    }

    @objc private func toggleHover() {
        hoverEnabled.toggle()
    }

    @objc private func toggleSound() {
        soundEnabled.toggle()
    }

    @objc private func toggleAutoHide() {
        autoHideEnabled.toggle()
    }

    private func activateToastTarget() {
        hideToast()
        if let target = lastToastTarget {
            AppActivation.jumpToSession(target)
        } else {
            focusOrca()
        }
    }

    private func showToast(_ event: SquadStateMachine.ToastEvent) {
        let ownerFrontmost = AppActivation.isOwnerFrontmost(isOrca: event.isOrca, kind: event.kind)
        guard stateMachine.shouldShowToast(
            sessionID: event.sessionID,
            isAttention: event.isAttention,
            subtitle: event.subtitle,
            isOwnerFrontmost: ownerFrontmost
        ) else { return }

        lastToastTarget = event.jumpTarget
        toastDismissWork?.cancel()
        toastView.titleText = event.title
        toastView.subtitleText = event.subtitle
        toastView.variant = event.variant
        toastView.isAttention = event.isAttention

        let frame = LayoutGeometry.toastRect(
            placement: placement,
            indicatorRect: indicatorScreenRect,
            screenFrame: screen.frame
        )
        toastWindow.alphaValue = 1.0
        toastWindow.setFrame(frame, display: true)
        toastWindow.orderFrontRegardless()

        if soundEnabled && !ownerFrontmost {
            let soundName = event.isAttention ? NSSound.Name("Glass") : NSSound.Name("Tink")
            if let snd = NSSound(named: soundName) {
                snd.volume = 0.45
                snd.play()
            }
        }

        let duration: TimeInterval = event.isAttention ? 5.0 : 3.0
        toastHideAt = ProcessInfo.processInfo.systemUptime + duration
        let work = DispatchWorkItem { [weak self] in self?.hideToast() }
        toastDismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    private func hideToast() {
        toastDismissWork?.cancel()
        toastDismissWork = nil
        toastHideAt = nil
        toastWindow.alphaValue = 0
        toastWindow.setFrame(NSRect(x: -10000, y: -10000, width: 1, height: 1), display: false)
        toastWindow.orderOut(nil)
    }

    private func updateVisibilityForInactivity() {
        if !squad.isEmpty || !autoHideEnabled {
            if isDeepHidden {
                isDeepHidden = false
                let r = indicatorScreenRect
                indicatorWindow.setFrame(r, display: true)
                indicatorWindow.orderFrontRegardless()
                indicatorView.needsDisplay = true
            }
            return
        }
        let idleSeconds = stateMachine.lastActivityAt.map { Date().timeIntervalSince($0) } ?? .infinity
        let shouldHide = idleSeconds > 30 * 60
        if shouldHide && !isDeepHidden {
            isDeepHidden = true
            indicatorWindow.orderOut(nil)
        } else if !shouldHide && isDeepHidden {
            isDeepHidden = false
            let r = indicatorScreenRect
            indicatorWindow.setFrame(r, display: true)
            indicatorWindow.orderFrontRegardless()
            indicatorView.needsDisplay = true
        }
    }

    @objc private func togglePanelFromMenu() {
        setExpanded(!expanded)
    }

    @objc private func focusOrca() {
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.stablyai.orca").first {
            app.activate()
        }
    }

    private func setExpanded(_ on: Bool) {
        guard expanded != on else { return }
        if on { hideToast() }
        expanded = on
        let listView = listController.view
        if on {
            notchView.expanded = true
            listView.translatesAutoresizingMaskIntoConstraints = false
            listView.alphaValue = 1
            notchView.addSubview(listView)
            NSLayoutConstraint.activate([
                listView.topAnchor.constraint(equalTo: notchView.topAnchor, constant: 6),
                listView.leadingAnchor.constraint(equalTo: notchView.leadingAnchor, constant: 8),
                listView.trailingAnchor.constraint(equalTo: notchView.trailingAnchor, constant: -8),
            ])
        }
        if on {
            listController.setPanelVisible(true)
            window.ignoresMouseEvents = false
            window.setFrame(expandedFrame(), display: true)
            animatePanelLayer(open: true)
        } else {
            listController.setPanelVisible(false)
            updateVisibilityForInactivity()
            if !isDeepHidden {
                indicatorWindow.orderFrontRegardless()
            }
            window.ignoresMouseEvents = true
            // User just viewed the panel — acknowledge & clear finished green checkmarks when closing
            if !stateMachine.doneSessions.isEmpty {
                stateMachine.acknowledgeDone()
                rebuildSquad(from: listController.sessions)
            }
            animatePanelLayer(open: false) { [weak self] in
                guard let self, !self.expanded else { return }
                self.notchView.expanded = false
                listView.removeFromSuperview()
                self.window.setFrame(self.collapsedFrame(), display: true)
                self.updateVisibilityForInactivity()
                if !self.isDeepHidden {
                    self.indicatorWindow.orderFrontRegardless()
                }
            }
        }
    }

    private var animating = false
    private var sigSource: DispatchSourceSignal?

    private func animatePanelLayer(open: Bool, completion: (() -> Void)? = nil) {
        guard let layer = notchView.layer else { completion?(); return }
        let b = notchView.bounds
        let anchor: CGPoint = (placement == .notch) ? CGPoint(x: 0.5, y: 1) : CGPoint(x: 0.5, y: 0.5)
        layer.anchorPoint = anchor
        layer.position = CGPoint(x: b.minX + b.width * anchor.x, y: b.minY + b.height * anchor.y)
        let small = (placement == .notch)
            ? CATransform3DMakeScale(0.25, 0.06, 1)
            : CATransform3DMakeScale(0.92, 0.92, 1)
        let from = open ? small : CATransform3DIdentity
        let to = open ? CATransform3DIdentity : small
        animating = true
        layer.transform = to
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            self?.animating = false
            if !open { layer.transform = CATransform3DIdentity }
            completion?()
        }
        let anim = CABasicAnimation(keyPath: "transform")
        anim.fromValue = NSValue(caTransform3D: from)
        anim.toValue = NSValue(caTransform3D: to)
        anim.duration = 0.18
        anim.timingFunction = CAMediaTimingFunction(name: open ? .easeOut : .easeIn)
        layer.add(anim, forKey: anim.keyPath)
        CATransaction.commit()
    }

    private func rebuildSquad(from sessions: [AgentSession]) {
        stateMachine.autoHideEnabled = autoHideEnabled
        let out = stateMachine.update(sessions: sessions)
        if out.chatFeedChanged {
            listController.chatFeed = stateMachine.chatFeed
        }
        listController.variantOverrides = out.variantMap
        listController.doneSessionIDs = out.doneIDs

        squad = out.squad
        let r = indicatorScreenRect
        let shouldHide = out.shouldDeepHide

        if shouldHide {
            if !isDeepHidden {
                isDeepHidden = true
                indicatorWindow.orderOut(nil)
            }
            indicatorView.squad = out.squad
        } else {
            let wasHidden = isDeepHidden
            isDeepHidden = false
            let dragBlocked = (placement == .floating && isDragging)
            if !dragBlocked && (wasHidden || indicatorWindow.frame != r) {
                indicatorWindow.setFrame(r, display: true)
            }
            if wasHidden {
                indicatorWindow.orderFrontRegardless()
            }
            // Assign squad AFTER resizing indicatorWindow so draw() always uses fresh bounds
            indicatorView.squad = out.squad
            indicatorView.needsDisplay = true
            if expanded {
                let ef = expandedFrame()
                if window.frame != ef {
                    window.setFrame(ef, display: true)
                }
            }
        }

        for event in out.toasts {
            showToast(event)
        }
    }

    private func rescan(includeProcesses: Bool) {
        scanLock.lock()
        if isScanning {
            pendingScan = true
            pendingIncludeProcesses = pendingIncludeProcesses || includeProcesses
            scanLock.unlock()
            return
        }
        isScanning = true
        scanLock.unlock()

        scanQueue.async { [weak self] in
            var nextInclude = includeProcesses
            while true {
                guard let self else { return }
                autoreleasepool {
                    if nextInclude {
                        var seen = Set<String>()
                        var cwdIndex: [String: Int] = [:]
                        var openCodeFound = false
                        for snap in self.discovery.liveTranscripts() {
                            if snap.kind == .opencode {
                                openCodeFound = true
                            } else if let path = snap.transcriptPath {
                                seen.insert(path)
                            } else if snap.kind == .claude, let cwd = snap.cwd {
                                let encoded = cwd.replacingOccurrences(of: "/", with: "-")
                                let i = cwdIndex[encoded, default: 0]
                                cwdIndex[encoded] = i + 1
                                seen.insert("cwd#\(encoded)#\(i)")
                            }
                        }
                        self.cachedOpenCodeAlive = openCodeFound
                        for p in seen { self.missCounts[p] = 0 }
                        for (p, n) in self.missCounts where !seen.contains(p) {
                            if n + 1 >= 2 { self.missCounts.removeValue(forKey: p) } else { self.missCounts[p] = n + 1 }
                        }
                        var live = Set<String>()
                        var cwdCounts: [String: Int] = [:]
                        for key in self.missCounts.keys {
                            if key.hasPrefix("cwd#") {
                                let encoded = String(key.dropFirst(4).split(separator: "#")[0])
                                cwdCounts[encoded, default: 0] += 1
                            } else {
                                live.insert(key)
                            }
                        }
                        self.cachedLive = live
                        self.cachedCwdCounts = cwdCounts
                    }
                    let result = self.scanner.scan(
                        live: self.cachedLive,
                        claudeCwdCounts: self.cachedCwdCounts,
                        openCodeAlive: self.cachedOpenCodeAlive
                    )
                    DispatchQueue.main.async {
                        self.listController.sessions = result
                        self.rebuildSquad(from: result)
                        if !self.expanded, !self.animating {
                            if self.window.frame != self.collapsedFrame() {
                                self.window.setFrame(self.collapsedFrame(), display: true)
                            }
                        }
                        self.updateTickCadence()
                    }
                }
                self.scanLock.lock()
                if self.pendingScan {
                    nextInclude = self.pendingIncludeProcesses
                    self.pendingScan = false
                    self.pendingIncludeProcesses = false
                    self.scanLock.unlock()
                } else {
                    self.isScanning = false
                    self.scanLock.unlock()
                    break
                }
            }
        }
    }

    private func updateTickCadence() {
        let hasActiveAnim = !isDeepHidden && squad.contains { $0.mood == .working || $0.mood == .attention }
        let edgeInMotion = (placement == .leftEdge || placement == .rightEdge)
            && indicatorView.edgeReveal > 0.005 && indicatorView.edgeReveal < 0.995
        if hasActiveAnim || edgeInMotion {
            setTickInterval(0.06)   // ~16fps smooth animation only when moving
        } else {
            setTickInterval(0.20)   // 5Hz ultra-light hover check when idle/sleeping/hidden
        }
    }

    private func tick() {
        let loc = NSEvent.mouseLocation
        var edgeMoved = false

        // Hard failsafe: guarantee toast ALWAYS disappears on time and never lingers
        if let deadline = toastHideAt, ProcessInfo.processInfo.systemUptime >= deadline {
            hideToast()
        }

        // Smooth edge peek-out animation for left/right edge modes (2/3 peeking -> full body on hover)
        if !isDeepHidden && (placement == .leftEdge || placement == .rightEdge) {
            let nearEdge = indicatorScreenRect.insetBy(dx: -8, dy: -8).contains(loc) || expanded
            let target: CGFloat = nearEdge ? 1.0 : 0.0
            let cur = indicatorView.edgeReveal
            if abs(target - cur) > 0.005 {
                indicatorView.edgeReveal = cur + (target - cur) * 0.28
                edgeMoved = true
            } else if cur != target {
                indicatorView.edgeReveal = target
                edgeMoved = true
            }
        } else if indicatorView.edgeReveal != 1.0 {
            indicatorView.edgeReveal = 1.0
        }

        // Intentional hover-to-open (skip when deep-hidden after 30m inactivity)
        let activeDrag = (placement == .floating && isDragging)
        if hoverEnabled, !animating, !activeDrag, !isDeepHidden {
            let now = ProcessInfo.processInfo.systemUptime
            if !expanded {
                if hoverTriggerRect.contains(loc) {
                    if let enterAt = hoverEnterAt {
                        if now - enterAt > 0.22 {
                            hoverEnterAt = nil
                            hoverExitAt = nil
                            setExpanded(true)
                        }
                    } else {
                        hoverEnterAt = now
                    }
                } else {
                    hoverEnterAt = nil
                }
            } else {
                hoverEnterAt = nil
                let keepOpenRect = window.frame.insetBy(dx: -14, dy: -14)
                if keepOpenRect.contains(loc) || hoverTriggerRect.contains(loc) {
                    hoverExitAt = nil
                } else {
                    if let exitAt = hoverExitAt {
                        if now - exitAt > 0.35 {
                            hoverExitAt = nil
                            setExpanded(false)
                        }
                    } else {
                        hoverExitAt = now
                    }
                }
            }
        }

        // Only redraw indicatorView when a buddy is actually animating!
        let hasActiveAnim = !isDeepHidden && squad.contains { $0.mood == .working || $0.mood == .attention }
        if hasActiveAnim {
            frame += 1
            indicatorView.t = CGFloat(frame) * 0.06
        }
        if edgeMoved || hasActiveAnim {
            setTickInterval(0.06)
        } else {
            setTickInterval(0.20)
        }
    }
}

#if TESTING
TestRunner.runAll()
#else
// Debug: `./AgentNotch --scan` prints one discovery + scan cycle and exits.
if CommandLine.arguments.contains("--scan") {
    let snaps = ProcessDiscovery().liveTranscripts()
    print("== process discovery ==")
    for s in snaps { print("\(s.kind.rawValue): path=\(s.transcriptPath ?? "nil") cwd=\(s.cwd ?? "nil")") }
    var live = Set<String>()
    var cwdCounts: [String: Int] = [:]
    for s in snaps {
        if let p = s.transcriptPath { live.insert(p) }
        else if s.kind == .claude, let c = s.cwd { cwdCounts[c.replacingOccurrences(of: "/", with: "-"), default: 0] += 1 }
    }
    print("== sessions ==")
    let ocAlive = snaps.contains { $0.kind == .opencode }
    for s in SessionScanner().scan(live: live, claudeCwdCounts: cwdCounts, openCodeAlive: ocAlive) {
        print("\(s.kind.rawValue) [\(s.title)] live=\(s.isLive) busy=\(s.isBusy) mtime=\(-s.lastModified.timeIntervalSinceNow)s kids=\(s.children.count)")
    }
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
#endif
