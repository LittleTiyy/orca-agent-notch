import AppKit
import CoreGraphics
import Darwin
import Foundation
import SQLite3

// MARK: - Minimal Zero-Dependency Test Harness

private final class TestSuite {
    var passed = 0
    var failed = 0
    private var currentFailures: [String] = []

    func run(_ name: String, _ body: () throws -> Void) {
        currentFailures.removeAll()
        do {
            try body()
        } catch {
            currentFailures.append("Thrown error: \(error)")
        }
        if currentFailures.isEmpty {
            passed += 1
            print("PASS  \(name)")
        } else {
            failed += 1
            print("FAIL  \(name)")
            for msg in currentFailures {
                print("      - \(msg)")
            }
        }
    }

    func expect(_ cond: Bool, _ msg: String, file: StaticString = #file, line: UInt = #line) {
        if !cond {
            currentFailures.append("\(msg) (\(URL(fileURLWithPath: "\(file)").lastPathComponent):\(line))")
        }
    }

    func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ msg: String = "", file: StaticString = #file, line: UInt = #line) {
        if actual != expected {
            let prefix = msg.isEmpty ? "" : "\(msg): "
            currentFailures.append("\(prefix)expected \(expected), got \(actual) (\(URL(fileURLWithPath: "\(file)").lastPathComponent):\(line))")
        }
    }
}

private func execSQL(_ dbPath: String, _ sql: String) throws {
    var db: OpaquePointer?
    guard sqlite3_open(dbPath, &db) == SQLITE_OK, let db else {
        let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
        if let db { sqlite3_close(db) }
        throw NSError(domain: "SQLiteFixture", code: 1, userInfo: [NSLocalizedDescriptionKey: msg])
    }
    defer { sqlite3_close(db) }
    var err: UnsafeMutablePointer<CChar>?
    if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
        let msg = err.map { String(cString: $0) } ?? "exec failed"
        sqlite3_free(err)
        throw NSError(domain: "SQLiteFixture", code: 2, userInfo: [NSLocalizedDescriptionKey: msg])
    }
}

private func cgWindowInfo(for windowNumber: Int) -> [String: Any]? {
    let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
    return list.first { ($0[kCGWindowNumber as String] as? Int) == windowNumber }
}

private func normalizePath(_ p: String) -> String {
    p.hasPrefix("/private/var/") ? String(p.dropFirst("/private".count)) : p
}

private func openFDCount() -> Int {
    guard let entries = try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd") else { return -1 }
    return entries.count
}

private func findSubviews<T: NSView>(of type: T.Type, in root: NSView) -> [T] {
    var result: [T] = []
    if let match = root as? T { result.append(match) }
    for sub in root.subviews {
        result.append(contentsOf: findSubviews(of: type, in: sub))
    }
    return result
}

private func makeSession(
    id: String,
    kind: AgentKind = .antigravity,
    title: String = "workspace",
    snippet: String = "done reply",
    prompt: String = "task",
    lastModified: Date = Date(),
    isLive: Bool = true,
    orcaBusy: Bool? = false,
    needsAttention: Bool = false,
    isOrca: Bool = true,
    threadID: String = "",
    parentID: String? = nil,
    children: [AgentSession] = []
) -> AgentSession {
    var s = AgentSession(id: id, kind: kind, title: title, snippet: snippet, model: "test", lastModified: lastModified)
    s.prompt = prompt
    s.isLive = isLive
    s.orcaBusy = orcaBusy
    s.needsAttention = needsAttention
    s.isOrca = isOrca
    s.lastActivity = lastModified
    s.threadID = threadID
    s.parentID = parentID
    s.children = children
    return s
}

enum TestRunner {
    static func runAll() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let suite = TestSuite()
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("orca-agent-notch-tests-\(UUID().uuidString)")
        try! fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        // MARK: 1. Model & Markdown Preview
        suite.run("1.1 BuddyArt.variant determinism and distribution") {
            var buckets = Set<Int>()
            for i in 0..<60 {
                let id = "session-\(i)-alpha-\(i * 17)"
                let v1 = BuddyArt.variant(for: id)
                let v2 = BuddyArt.variant(for: id)
                suite.expectEqual(v1, v2, "variant must be deterministic")
                suite.expect((0..<6).contains(v1), "variant out of range: \(v1)")
                buckets.insert(v1)
            }
            suite.expectEqual(buckets.count, 6, "60 distinct IDs should hit all 6 variants")
        }

        suite.run("1.2 cleanMarkdownPreview strips markdown and truncates >110 chars") {
            let scanner = SessionScanner(home: tempRoot)
            let raw = """
            ## Summary Heading
            - First **bold** item with [Docs](https://example.com) and `inline_code`
            > quote line
            ```swift
            let x = 1
            print(x)
            ```
            __under__ --- end
            """
            let cleaned = scanner.cleanMarkdownPreview(raw)
            suite.expect(cleaned.contains("[代码]"), "code fence should become [代码], got: \(cleaned)")
            suite.expect(!cleaned.contains("##"), "heading marker should be stripped")
            suite.expect(!cleaned.contains("**"), "bold marker should be stripped")
            suite.expect(!cleaned.contains("__"), "underline marker should be stripped")
            suite.expect(!cleaned.contains("`"), "backtick should be stripped")
            suite.expect(!cleaned.contains("https://example.com"), "link URL should be stripped")
            suite.expect(cleaned.contains("Docs"), "link text should be preserved")
            suite.expect(!cleaned.contains("\n"), "newlines should be collapsed")

            let longText = String(repeating: "a", count: 140)
            let truncated = scanner.cleanMarkdownPreview(longText)
            suite.expect(truncated.hasSuffix("…"), "long preview should end with ellipsis")
            suite.expectEqual(truncated.count, 111, "truncated preview should be 110 chars + ellipsis")
        }

        suite.run("1.3 AgentSession busy/live/attention hybrid flags") {
            let now = Date()
            let orcaIdle = makeSession(id: "o1", lastModified: now, isLive: true, orcaBusy: false)
            suite.expect(!orcaIdle.isBusy, "exact orcaBusy=false must override recent timestamp")

            let orcaWorking = makeSession(id: "o2", lastModified: now.addingTimeInterval(-600), isLive: true, orcaBusy: true)
            suite.expect(orcaWorking.isBusy, "exact orcaBusy=true with live process must be busy")

            let deadWorking = makeSession(id: "o3", lastModified: now, isLive: false, orcaBusy: true)
            suite.expect(!deadWorking.isBusy, "dead process must never be busy")

            let termRecent = makeSession(id: "t1", lastModified: now.addingTimeInterval(-10), isLive: true, orcaBusy: nil)
            suite.expect(termRecent.isBusy, "terminal fallback should be busy within 30s")

            let termStale = makeSession(id: "t2", lastModified: now.addingTimeInterval(-45), isLive: true, orcaBusy: nil)
            suite.expect(!termStale.isBusy, "terminal fallback should not be busy after 30s")

            let childBusy = makeSession(id: "c1", lastModified: now, isLive: true, orcaBusy: false, needsAttention: true)
            let parent = makeSession(id: "p1", lastModified: now.addingTimeInterval(-100), isLive: false, orcaBusy: false, children: [childBusy])
            suite.expect(parent.anyLive, "anyLive should propagate from child")
            suite.expect(parent.anyAttention, "anyAttention should propagate from child")
            suite.expect(!parent.anyBusy, "anyBusy should remain false when child is not busy")
        }

        // MARK: 2. SQLite & JSONL Fixture Scanners
        suite.run("2.1 Orca SQLite fixture scanner") {
            let dbPath = tempRoot.appendingPathComponent("orca-fixture.db").path
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let nowMs = Int64(now.timeIntervalSince1970 * 1000)
            let oldTurnMs = Int64(now.addingTimeInterval(-40 * 60).timeIntervalSince1970 * 1000)
            let bumpedViewMs = Int64(now.addingTimeInterval(-20).timeIntervalSince1970 * 1000)
            let selfPid = Int32(getpid())

            try execSQL(dbPath, """
            CREATE TABLE agent_session_records (
                session_id TEXT PRIMARY KEY,
                record_json TEXT,
                adopted_native_id TEXT
            );
            CREATE TABLE journal_chat_state (
                session_id TEXT PRIMARY KEY,
                derived_turn_item_id TEXT,
                last_activity_at INTEGER
            );
            CREATE TABLE journal_items (
                session_id TEXT,
                sequence INTEGER,
                kind TEXT,
                message_role TEXT,
                lifecycle_state TEXT,
                turn_completed_at INTEGER,
                payload_json TEXT
            );

            INSERT INTO agent_session_records VALUES (
                's-busy',
                '{"provider":"antigravity","conversationName":"Active Task","location":{"workspaceId":"ws::/tmp/proj-alpha"},"lease":{"claimStatus":"live","ownerProcess":{"pid":\(selfPid)}},"updatedAt":\(nowMs)}',
                'native-1'
            );
            INSERT INTO journal_chat_state VALUES ('s-busy', 'turn-123', \(nowMs));
            INSERT INTO journal_items VALUES ('s-busy', 1, 'message', 'assistant', 'done', 0, '{"body":{"text":"**Working** on `patch`"}}');

            INSERT INTO agent_session_records VALUES (
                's-attn',
                '{"provider":"grok","conversationName":"Need Approval","location":{"workspaceId":"ws::/tmp/proj-beta"},"lease":{"claimStatus":"live","ownerProcess":{"pid":\(selfPid)}},"updatedAt":\(nowMs)}',
                'native-2'
            );
            INSERT INTO journal_chat_state VALUES ('s-attn', 'turn-456', \(nowMs));
            INSERT INTO journal_items VALUES ('s-attn', 1, 'tool', 'assistant', 'running', 0, '{"tool":"ask_question"}');

            INSERT INTO agent_session_records VALUES (
                's-viewed',
                '{"provider":"codex","conversationName":"Old Viewed","location":{"workspaceId":"ws::/tmp/proj-gamma"},"lease":{"claimStatus":"live","ownerProcess":{"pid":\(selfPid)}},"updatedAt":\(bumpedViewMs)}',
                'native-3'
            );
            INSERT INTO journal_chat_state VALUES ('s-viewed', '', \(bumpedViewMs));
            INSERT INTO journal_items VALUES ('s-viewed', 1, 'message', 'assistant', 'done', \(oldTurnMs), '{"body":{"blocks":[{"text":"## Done reply"}]}}');

            INSERT INTO agent_session_records VALUES (
                's-empty',
                '{"provider":"claude","conversationName":"Never Ran","location":{"workspaceId":"ws::/tmp/proj-delta"},"lease":{"claimStatus":"live","ownerProcess":{"pid":\(selfPid)}},"updatedAt":\(nowMs)}',
                'native-4'
            );
            INSERT INTO journal_chat_state VALUES ('s-empty', '', \(nowMs));
            """)

            let scanner = SessionScanner(home: tempRoot, orcaDBPath: dbPath)
            let sessions = scanner.scanOrca(now: now)
            suite.expectEqual(sessions.count, 3, "zero-turn session should be skipped")
            let byID = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })

            if let busy = byID["orca:s-busy"] {
                suite.expect(busy.isBusy, "derived_turn_item_id should mark s-busy as busy")
                suite.expect(!busy.needsAttention, "s-busy should not need attention")
                suite.expectEqual(busy.snippet, "Working on patch", "markdown should be cleaned")
                suite.expectEqual(busy.title, "proj-alpha", "workspace name extracted")
            } else {
                suite.expect(false, "missing orca:s-busy")
            }

            if let attn = byID["orca:s-attn"] {
                suite.expect(attn.needsAttention, "running ask_question should trigger needsAttention")
                suite.expectEqual(attn.kind, .grok, "grok kind expected")
            } else {
                suite.expect(false, "missing orca:s-attn")
            }

            if let viewed = byID["orca:s-viewed"] {
                suite.expect(!viewed.isBusy, "viewed session must not be busy")
                let expectedDate = Date(timeIntervalSince1970: TimeInterval(oldTurnMs) / 1000.0)
                suite.expect(abs(viewed.lastModified.timeIntervalSince(expectedDate)) < 0.001,
                             "lastModified must use turn_completed_at, not view-only updatedAt")
                suite.expectEqual(viewed.snippet, "Done reply", "blocks[0].text should be extracted and cleaned")
            } else {
                suite.expect(false, "missing orca:s-viewed")
            }
        }

        suite.run("2.2 OpenCode SQLite fixture scanner") {
            let dbPath = tempRoot.appendingPathComponent("opencode-fixture.db").path
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let nowMs = Int64(now.timeIntervalSince1970 * 1000)
            let recentMs = Int64(now.addingTimeInterval(-30).timeIntervalSince1970 * 1000)

            try execSQL(dbPath, """
            CREATE TABLE session (
                id TEXT PRIMARY KEY,
                directory TEXT,
                title TEXT,
                model TEXT,
                time_archived INTEGER,
                parent_id TEXT,
                time_updated INTEGER
            );
            CREATE TABLE message (
                id TEXT PRIMARY KEY,
                session_id TEXT,
                time_created INTEGER,
                time_updated INTEGER,
                data TEXT
            );
            CREATE TABLE part (
                id TEXT PRIMARY KEY,
                session_id TEXT,
                time_updated INTEGER,
                data TEXT
            );

            INSERT INTO session VALUES ('oc-run', '/tmp/oc-alpha', 'New session - 2026', '{"id":"oc-model-1"}', NULL, NULL, \(nowMs));
            INSERT INTO message VALUES ('m1', 'oc-run', \(recentMs), \(recentMs), '{"role":"assistant","time":{},"modelID":"m-run"}');
            INSERT INTO part VALUES ('p1', 'oc-run', \(recentMs), '{"type":"tool","tool":"bash","state":{"status":"running"}}');
            INSERT INTO part VALUES ('p2', 'oc-run', \(recentMs), '{"type":"text","text":"**Running** tests"}');

            INSERT INTO session VALUES ('oc-ask', '/tmp/oc-beta', 'Ask Title', '{"id":"oc-model-2"}', NULL, NULL, \(nowMs));
            INSERT INTO message VALUES ('m2', 'oc-ask', \(recentMs), \(recentMs), '{"role":"assistant","time":{}}');
            INSERT INTO part VALUES ('p3', 'oc-ask', \(recentMs), '{"type":"tool","tool":"question","state":{"status":"pending"}}');

            INSERT INTO session VALUES ('oc-done', '/tmp/oc-gamma', 'Done Title', '{"id":"oc-model-3"}', NULL, NULL, \(nowMs));
            INSERT INTO message VALUES ('m3', 'oc-done', \(recentMs), \(recentMs), '{"role":"assistant","time":{"completed":\(nowMs)},"finish":"stop"}');
            INSERT INTO part VALUES ('p4', 'oc-done', \(recentMs), '{"type":"text","text":"All done"}');

            INSERT INTO session VALUES ('oc-arch', '/tmp/oc-arch', 'Archived', '{}', \(nowMs), NULL, \(nowMs));
            INSERT INTO message VALUES ('m4', 'oc-arch', \(recentMs), \(recentMs), '{"role":"assistant","time":{}}');

            INSERT INTO session VALUES ('oc-sub', '/tmp/oc-sub', 'Subagent', '{}', NULL, 'oc-run', \(nowMs));
            INSERT INTO message VALUES ('m5', 'oc-sub', \(recentMs), \(recentMs), '{"role":"assistant","time":{}}');
            """)

            let scanner = SessionScanner(home: tempRoot, openCodeDBPath: dbPath)
            let sessions = scanner.scanOpenCode(processAlive: true, excludingIDs: [], now: now)
            suite.expectEqual(sessions.count, 3, "archived and subagent rows must be filtered out")
            let byID = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })

            if let run = byID["opencode:oc-run"] {
                suite.expect(run.isBusy, "running tool should make OpenCode session busy")
                suite.expect(!run.needsAttention, "bash tool should not need attention")
                suite.expectEqual(run.prompt, "", "New session - prefix should be stripped")
                suite.expectEqual(run.snippet, "Running tests", "reply markdown should be cleaned")
            } else {
                suite.expect(false, "missing opencode:oc-run")
            }

            if let ask = byID["opencode:oc-ask"] {
                suite.expect(ask.needsAttention, "pending question tool must trigger needsAttention")
                suite.expect(ask.isBusy, "pending question session should be busy")
            } else {
                suite.expect(false, "missing opencode:oc-ask")
            }

            if let done = byID["opencode:oc-done"] {
                suite.expect(!done.isBusy, "completed assistant turn must not be busy")
                suite.expectEqual(done.snippet, "All done")
            } else {
                suite.expect(false, "missing opencode:oc-done")
            }
        }

        suite.run("2.3 Codex JSONL timestamps, housekeeping guard & groupCodex dedup") {
            let scanner = SessionScanner(home: tempRoot)
            let f1 = tempRoot.appendingPathComponent("codex-frac.jsonl")
            let f1Lines = [
                #"{"type":"event_msg","timestamp":"2026-12-23T06:00:00.123Z","payload":{"type":"user_message","message":"Fix bug"}}"#,
                #"{"type":"response_item","timestamp":"2026-12-23T06:01:05.456Z","payload":{"type":"message","content":[{"type":"text","text":"Fixed cleanly"}]}}"#,
                #"{"type":"system","timestamp":"2026-12-23T06:59:00.000Z","payload":{"type":"away_summary"}}"#,
            ].joined(separator: "\n")
            try f1Lines.write(to: f1, atomically: true, encoding: .utf8)
            let info1 = scanner.tailInfo(of: f1)
            suite.expectEqual(info1.prompt, "Fix bug")
            suite.expectEqual(info1.snippet, "Fixed cleanly")
            let expectedFrac = ISO8601DateFormatter()
            expectedFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            suite.expectEqual(info1.activity, expectedFrac.date(from: "2026-12-23T06:01:05.456Z"),
                              "housekeeping system line must not override real message activity")

            let f2 = tempRoot.appendingPathComponent("codex-nofrac.jsonl")
            let f2Lines = [
                #"{"type":"event_msg","timestamp":"2026-12-23T07:02:03Z","payload":{"type":"agent_message","content":"No frac"}}"#,
            ].joined(separator: "\n")
            try f2Lines.write(to: f2, atomically: true, encoding: .utf8)
            let info2 = scanner.tailInfo(of: f2)
            let noFrac = ISO8601DateFormatter()
            noFrac.formatOptions = [.withInternetDateTime]
            suite.expectEqual(info2.activity, noFrac.date(from: "2026-12-23T07:02:03Z"),
                              "timestamps without fractional seconds must parse")

            // Duplicate threadID + child folding must not crash
            let t0 = Date(timeIntervalSince1970: 1_800_000_000)
            let rootA = makeSession(id: "r1", kind: .codex, lastModified: t0, isLive: false, threadID: "dup-thread")
            let rootB = makeSession(id: "r2", kind: .codex, lastModified: t0.addingTimeInterval(30), isLive: true, threadID: "dup-thread")
            let child = makeSession(id: "c1", kind: .codex, lastModified: t0.addingTimeInterval(10), isLive: false, threadID: "child-thread", parentID: "dup-thread")
            let grouped = scanner.groupCodex([rootA, rootB, child])
            suite.expectEqual(grouped.count, 1, "duplicate threadID + child should fold into 1 root group")
            suite.expectEqual(grouped.first?.id, "r2", "newest duplicate should win")
            suite.expectEqual(grouped.first?.children.count, 1, "child should attach to root")
            suite.expect(grouped.first?.children.first?.isLive == true, "child should inherit parent liveness")
        }

        suite.run("2.4 SessionScanner.scan cross-source dedup, 6h filter & global sort") {
            let scanHome = tempRoot.appendingPathComponent("scan-home-\(UUID().uuidString)")
            let codexDir = scanHome.appendingPathComponent(".codex/sessions/2026/12/25")
            try fm.createDirectory(at: codexDir, withIntermediateDirectories: true)

            let now = Date()
            let nowMs = Int64(now.timeIntervalSince1970 * 1000)
            let selfPid = Int32(getpid())
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

            let orcaDB = scanHome.appendingPathComponent("orca-scan.db").path
            try execSQL(orcaDB, """
            CREATE TABLE agent_session_records (session_id TEXT PRIMARY KEY, record_json TEXT, adopted_native_id TEXT);
            CREATE TABLE journal_chat_state (session_id TEXT PRIMARY KEY, derived_turn_item_id TEXT, last_activity_at INTEGER);
            CREATE TABLE journal_items (session_id TEXT, sequence INTEGER, kind TEXT, message_role TEXT, lifecycle_state TEXT, turn_completed_at INTEGER, payload_json TEXT);

            INSERT INTO agent_session_records VALUES ('s-agy-attn', '{"provider":"antigravity","conversationName":"Attn","location":{"workspaceId":"ws::/tmp/w1"},"lease":{"claimStatus":"live","ownerProcess":{"pid":\(selfPid)}},"updatedAt":\(nowMs)}', 'native-agy-1');
            INSERT INTO journal_chat_state VALUES ('s-agy-attn', 'turn-a', \(nowMs));
            INSERT INTO journal_items VALUES ('s-agy-attn', 1, 'tool', 'assistant', 'running', 0, '{"tool":"ask_question"}');

            INSERT INTO agent_session_records VALUES ('s-codex-1', '{"provider":"codex","conversationName":"Cx","location":{"workspaceId":"ws::/tmp/w2"},"lease":{"claimStatus":"live","ownerProcess":{"pid":\(selfPid)}},"updatedAt":\(nowMs)}', 'native-codex-1');
            INSERT INTO journal_chat_state VALUES ('s-codex-1', '', \(nowMs - 100_000));
            INSERT INTO journal_items VALUES ('s-codex-1', 1, 'message', 'assistant', 'done', \(nowMs - 100_000), '{"body":{"text":"Orca codex"}}');

            INSERT INTO agent_session_records VALUES ('s-oc-1', '{"provider":"opencode","conversationName":"OC","location":{"workspaceId":"ws::/tmp/w3"},"lease":{"claimStatus":"live","ownerProcess":{"pid":\(selfPid)}},"updatedAt":\(nowMs)}', 'native-oc-1');
            INSERT INTO journal_chat_state VALUES ('s-oc-1', '', \(nowMs - 200_000));
            INSERT INTO journal_items VALUES ('s-oc-1', 1, 'message', 'assistant', 'done', \(nowMs - 200_000), '{"body":{"text":"Orca opencode"}}');
            """)

            let ocDB = scanHome.appendingPathComponent("opencode-scan.db").path
            try execSQL(ocDB, """
            CREATE TABLE session (id TEXT PRIMARY KEY, directory TEXT, title TEXT, model TEXT, time_archived INTEGER, parent_id TEXT, time_updated INTEGER);
            CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, time_updated INTEGER, data TEXT);
            CREATE TABLE part (id TEXT PRIMARY KEY, session_id TEXT, time_updated INTEGER, data TEXT);

            INSERT INTO session VALUES ('native-oc-1', '/tmp/w3', 'Dup OC', '{}', NULL, NULL, \(nowMs - 40_000));
            INSERT INTO message VALUES ('m1', 'native-oc-1', \(nowMs - 40_000), \(nowMs - 40_000), '{"role":"assistant","time":{"completed":\(nowMs - 40_000)},"finish":"stop"}');
            INSERT INTO part VALUES ('p1', 'native-oc-1', \(nowMs - 40_000), '{"type":"text","text":"Dup"}');

            INSERT INTO session VALUES ('oc-standalone-2', '/tmp/w4', 'Solo OC', '{}', NULL, NULL, \(nowMs - 50_000));
            INSERT INTO message VALUES ('m2', 'oc-standalone-2', \(nowMs - 50_000), \(nowMs - 50_000), '{"role":"assistant","time":{"completed":\(nowMs - 50_000)},"finish":"stop"}');
            INSERT INTO part VALUES ('p2', 'oc-standalone-2', \(nowMs - 50_000), '{"type":"text","text":"Standalone OC"}');
            """)

            func writeCodex(name: String, threadID: String, ageSeconds: TimeInterval, text: String) throws {
                let url = codexDir.appendingPathComponent(name)
                let tsDate = now.addingTimeInterval(-ageSeconds)
                let lines = [
                    #"{"type":"session_meta","payload":{"id":"\#(threadID)","cwd":"/tmp/cx-ws"}}"#,
                    #"{"type":"response_item","timestamp":"\#(iso.string(from: tsDate))","payload":{"type":"message","content":[{"type":"text","text":"\#(text)"}]}}"#,
                ].joined(separator: "\n")
                try lines.write(to: url, atomically: true, encoding: .utf8)
                try fm.setAttributes([.modificationDate: tsDate], ofItemAtPath: url.path)
            }

            try writeCodex(name: "rollout-dup-id.jsonl", threadID: "native-codex-1", ageSeconds: 1000, text: "Dup id")
            try writeCodex(name: "rollout-dup-time.jsonl", threadID: "other-codex-near", ageSeconds: 150, text: "Dup time")
            try writeCodex(name: "rollout-keep.jsonl", threadID: "codex-standalone-keep", ageSeconds: 900, text: "Keep me")
            try writeCodex(name: "rollout-old.jsonl", threadID: "codex-old-8h", ageSeconds: 8 * 3600, text: "Too old")

            let scanner = SessionScanner(home: scanHome, orcaDBPath: orcaDB, openCodeDBPath: ocDB)
            let results = scanner.scan(live: [], claudeCwdCounts: [:], openCodeAlive: true, now: now)
            let keepPath = normalizePath(codexDir.appendingPathComponent("rollout-keep.jsonl").path)
            suite.expectEqual(
                results.map { normalizePath($0.id) },
                ["orca:s-agy-attn", "opencode:oc-standalone-2", "orca:s-codex-1", "orca:s-oc-1", keepPath],
                "cross-source dedup, 6h filter, and global sort order must match"
            )
        }

        suite.run("2.5 scanClaude & scanStandaloneAntigravity offline directory fixtures") {
            let home2 = tempRoot.appendingPathComponent("home2-\(UUID().uuidString)")
            let now = Date()
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

            let claudeProj = home2.appendingPathComponent(".claude/projects/-tmp-myproj")
            let subDir = claudeProj.appendingPathComponent("sess-new/subagents")
            try fm.createDirectory(at: subDir, withIntermediateDirectories: true)

            let sessNew = claudeProj.appendingPathComponent("sess-new.jsonl")
            let sessOld = claudeProj.appendingPathComponent("sess-old.jsonl")
            let subRecent = subDir.appendingPathComponent("agent-recent.jsonl")
            let subStale = subDir.appendingPathComponent("agent-stale.jsonl")

            let lineNew = #"{"type":"assistant","timestamp":"\#(iso.string(from: now.addingTimeInterval(-10)))","message":{"model":"claude-sonnet-4","content":[{"type":"text","text":"Latest claude"}]}}"#
            let lineOld = #"{"type":"assistant","timestamp":"\#(iso.string(from: now.addingTimeInterval(-120)))","message":{"model":"claude-sonnet-4","content":[{"type":"text","text":"Older claude"}]}}"#
            let lineSubRecent = #"{"type":"user","timestamp":"\#(iso.string(from: now.addingTimeInterval(-20)))","message":{"content":"Check tests"}}"#
            let lineSubStale = #"{"type":"user","timestamp":"\#(iso.string(from: now.addingTimeInterval(-7 * 3600)))","message":{"content":"Old task"}}"#

            try lineNew.write(to: sessNew, atomically: true, encoding: .utf8)
            try lineOld.write(to: sessOld, atomically: true, encoding: .utf8)
            try lineSubRecent.write(to: subRecent, atomically: true, encoding: .utf8)
            try lineSubStale.write(to: subStale, atomically: true, encoding: .utf8)

            try fm.setAttributes([.modificationDate: now.addingTimeInterval(-10)], ofItemAtPath: sessNew.path)
            try fm.setAttributes([.modificationDate: now.addingTimeInterval(-120)], ofItemAtPath: sessOld.path)
            try fm.setAttributes([.modificationDate: now.addingTimeInterval(-20)], ofItemAtPath: subRecent.path)
            try fm.setAttributes([.modificationDate: now.addingTimeInterval(-7 * 3600)], ofItemAtPath: subStale.path)

            let agyRoot = home2.appendingPathComponent(".gemini/antigravity/brain")
            let agyLiveLog = agyRoot.appendingPathComponent("conv-live/.system_generated/logs")
            let agyExclLog = agyRoot.appendingPathComponent("conv-excluded/.system_generated/logs")
            let agyTemp = agyRoot.appendingPathComponent("tempmediaStorage")
            try fm.createDirectory(at: agyLiveLog, withIntermediateDirectories: true)
            try fm.createDirectory(at: agyExclLog, withIntermediateDirectories: true)
            try fm.createDirectory(at: agyTemp, withIntermediateDirectories: true)

            let liveTrans = agyLiveLog.appendingPathComponent("transcript.jsonl")
            let exclTrans = agyExclLog.appendingPathComponent("transcript.jsonl")
            try lineNew.write(to: liveTrans, atomically: true, encoding: .utf8)
            try lineNew.write(to: exclTrans, atomically: true, encoding: .utf8)
            try fm.setAttributes([.modificationDate: now.addingTimeInterval(-5)], ofItemAtPath: liveTrans.path)
            try fm.setAttributes([.modificationDate: now.addingTimeInterval(-5)], ofItemAtPath: exclTrans.path)

            let scanner = SessionScanner(home: home2)
            let claudeSessions = scanner.scanClaude(live: [], cwdCounts: ["-tmp-myproj": 1], now: now)
            let claudeByID = Dictionary(uniqueKeysWithValues: claudeSessions.map { (normalizePath($0.id), $0) })
            if let newest = claudeByID[normalizePath(sessNew.path)] {
                suite.expect(newest.isLive, "cwdCounts=1 should mark newest Claude session live")
                suite.expectEqual(newest.children.count, 1, "only recent subagent should attach")
                suite.expect(newest.children.first?.isLive == true, "subagent should inherit parent liveness")
            } else {
                suite.expect(false, "missing sess-new.jsonl")
            }
            if let older = claudeByID[normalizePath(sessOld.path)] {
                suite.expect(!older.isLive, "second Claude session must not be live when cwdCounts=1")
            } else {
                suite.expect(false, "missing sess-old.jsonl")
            }

            let agySessions = scanner.scanStandaloneAntigravity(excludingIDs: ["conv-excluded"], now: now)
            suite.expectEqual(agySessions.map(\.id), ["agy-standalone:conv-live"], "tempmediaStorage and excluded ID must be skipped")
            suite.expect(agySessions.first?.isLive == true, "recent AGY transcript should be marked live")
        }

        suite.run("2.6 Orca friendly workspace/bot names & opencode2 provider") {
            let subWsID = "repo1::/Users/demo/MBA课程::workspace:dd708d8c-a726-4771-afe8-186eb54df790"
            let folderWsID = "folder:7b3a4012-695f-47db-9aa5-5ed130cab2e4"
            suite.expectEqual(
                SessionScanner.resolveOrcaWorkspaceTitle(workspaceId: folderWsID, botName: "AI日报技术顾问", worktreeNames: [:]),
                "AI日报技术顾问",
                "bot name must take precedence over folder UUID"
            )
            suite.expectEqual(
                SessionScanner.resolveOrcaWorkspaceTitle(workspaceId: subWsID, botName: nil, worktreeNames: [subWsID: "商业模式设计与创新"]),
                "商业模式设计与创新",
                "worktreeHistory mapping should resolve friendly sub-workspace name"
            )
            suite.expectEqual(
                SessionScanner.resolveOrcaWorkspaceTitle(workspaceId: subWsID, botName: nil, worktreeNames: [:]),
                "MBA课程",
                "unmapped sub-workspace should fall back to parent folder name, never workspace UUID"
            )
            suite.expectEqual(
                SessionScanner.resolveOrcaWorkspaceTitle(workspaceId: folderWsID, botName: nil, worktreeNames: [:]),
                "Orca Folder",
                "unmapped folder should not leak raw UUID"
            )

            let metaHome = tempRoot.appendingPathComponent("orca-meta-\(UUID().uuidString)")
            let botsDir = metaHome.appendingPathComponent(".orca/bots")
            let botFolder = botsDir.appendingPathComponent("bot")
            try fm.createDirectory(at: botFolder, withIntermediateDirectories: true)
            let botJSON = #"{"id":"bot-1","name":"AI日报技术顾问","agent":"antigravity"}"#
            try botJSON.write(to: botFolder.appendingPathComponent("bot.json"), atomically: true, encoding: .utf8)

            let wtHistoryURL = metaHome.appendingPathComponent("orca-usage-worktree-history.json")
            let wtJSON = #"{"schemaVersion":1,"worktrees":[["\#(subWsID)","商业模式设计与创新"]]}"#
            try wtJSON.write(to: wtHistoryURL, atomically: true, encoding: .utf8)

            let orcaDB = metaHome.appendingPathComponent("orca.db").path
            let botItemsDB = metaHome.appendingPathComponent("bot-items.sqlite").path
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let nowMs = Int64(now.timeIntervalSince1970 * 1000)
            let selfPid = Int32(getpid())

            try execSQL(orcaDB, """
            CREATE TABLE agent_session_records (session_id TEXT PRIMARY KEY, record_json TEXT, adopted_native_id TEXT);
            CREATE TABLE journal_chat_state (session_id TEXT PRIMARY KEY, derived_turn_item_id TEXT, last_activity_at INTEGER);
            CREATE TABLE journal_items (session_id TEXT, sequence INTEGER, kind TEXT, message_role TEXT, lifecycle_state TEXT, turn_completed_at INTEGER, payload_json TEXT);

            INSERT INTO agent_session_records VALUES ('chat-home', '{"provider":"antigravity","conversationName":"Home","location":{"workspaceId":"\(folderWsID)"},"lease":{"claimStatus":"live","ownerProcess":{"pid":\(selfPid)}},"updatedAt":\(nowMs)}', 'n-home');
            INSERT INTO journal_chat_state VALUES ('chat-home', 't-home', \(nowMs));

            INSERT INTO agent_session_records VALUES ('chat-sibling', '{"provider":"antigravity","conversationName":"Scheduled run","location":{"workspaceId":"\(folderWsID)"},"lease":{"claimStatus":"released","ownerProcess":{"pid":\(selfPid)}},"updatedAt":\(nowMs - 5000)}', 'n-sib');
            INSERT INTO journal_chat_state VALUES ('chat-sibling', '', \(nowMs - 5000));
            INSERT INTO journal_items VALUES ('chat-sibling', 1, 'message', 'assistant', 'done', \(nowMs - 5000), '{"body":{"text":"Run done"}}');

            INSERT INTO agent_session_records VALUES ('chat-subws', '{"provider":"opencode2","conversationName":"OC2 Task","location":{"workspaceId":"\(subWsID)"},"lease":{"claimStatus":"live","ownerProcess":{"pid":\(selfPid)}},"updatedAt":\(nowMs - 1000)}', 'n-oc2');
            INSERT INTO journal_chat_state VALUES ('chat-subws', 't-oc2', \(nowMs - 1000));
            """)

            try execSQL(botItemsDB, """
            CREATE TABLE items (uid TEXT PRIMARY KEY, owner_bot_id TEXT, chat_id TEXT, status TEXT, title TEXT, last_activity_at INTEGER, snoozed_until INTEGER);
            INSERT INTO items VALUES ('i-1', 'bot-1', 'chat-home', 'working', 'Daily draft', \(nowMs), NULL);
            """)

            let scanner = SessionScanner(
                home: metaHome,
                orcaDBPath: orcaDB,
                botItemsDBPath: botItemsDB,
                worktreeHistoryPath: wtHistoryURL.path,
                botsDir: botsDir,
                botLookAroundPath: metaHome.appendingPathComponent("missing-look-around.json").path
            )
            let sessions = scanner.scanOrca(now: now)
            let byID = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })

            if let homeSess = byID["orca:chat-home"] {
                suite.expectEqual(homeSess.title, "AI日报技术顾问", "Home chat should display Bot name")
                suite.expectEqual(homeSess.orcaBotName, "AI日报技术顾问")
                suite.expectEqual(homeSess.orcaSessionID, "chat-home")
            } else {
                suite.expect(false, "missing orca:chat-home")
            }
            if let sibSess = byID["orca:chat-sibling"] {
                suite.expectEqual(sibSess.title, "AI日报技术顾问", "sibling chat in same Bot folder must inherit Bot name")
                suite.expectEqual(sibSess.orcaBotName, "AI日报技术顾问")
            } else {
                suite.expect(false, "missing orca:chat-sibling")
            }
            if let subSess = byID["orca:chat-subws"] {
                suite.expectEqual(subSess.kind, .opencode, "opencode2 provider must map to .opencode")
                suite.expectEqual(subSess.title, "商业模式设计与创新", "sub-workspace should resolve friendly display name")
                suite.expectEqual(subSess.orcaWorkspaceID, subWsID, "full orcaWorkspaceID must be preserved for CLI jump")
            } else {
                suite.expect(false, "missing orca:chat-subws")
            }
        }

        suite.run("2.7 bot-items.sqlite needs_you attention detection & snooze filtering") {
            let botHome = tempRoot.appendingPathComponent("bot-ny-\(UUID().uuidString)")
            try fm.createDirectory(at: botHome, withIntermediateDirectories: true)
            let orcaDB = botHome.appendingPathComponent("orca.db").path
            let botItemsDB = botHome.appendingPathComponent("bot-items.sqlite").path
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let nowMs = Int64(now.timeIntervalSince1970 * 1000)
            let selfPid = Int32(getpid())

            try execSQL(orcaDB, """
            CREATE TABLE agent_session_records (session_id TEXT PRIMARY KEY, record_json TEXT, adopted_native_id TEXT);
            CREATE TABLE journal_chat_state (session_id TEXT PRIMARY KEY, derived_turn_item_id TEXT, last_activity_at INTEGER);
            CREATE TABLE journal_items (session_id TEXT, sequence INTEGER, kind TEXT, message_role TEXT, lifecycle_state TEXT, turn_completed_at INTEGER, payload_json TEXT);

            INSERT INTO agent_session_records VALUES ('chat-a', '{"provider":"antigravity","conversationName":"A","location":{"workspaceId":"folder:f1"},"lease":{"claimStatus":"released","ownerProcess":{"pid":\(selfPid)}},"updatedAt":\(nowMs)}', 'na');
            INSERT INTO journal_chat_state VALUES ('chat-a', '', \(nowMs));

            INSERT INTO agent_session_records VALUES ('chat-b', '{"provider":"antigravity","conversationName":"B","location":{"workspaceId":"folder:f1"},"lease":{"claimStatus":"released","ownerProcess":{"pid":\(selfPid)}},"updatedAt":\(nowMs)}', 'nb');
            INSERT INTO journal_chat_state VALUES ('chat-b', '', \(nowMs));
            INSERT INTO journal_items VALUES ('chat-b', 1, 'message', 'assistant', 'done', \(nowMs - 10_000), '{"body":{"text":"Snoozed reply"}}');

            INSERT INTO agent_session_records VALUES ('chat-c', '{"provider":"antigravity","conversationName":"C","location":{"workspaceId":"folder:f1"},"lease":{"claimStatus":"released","ownerProcess":{"pid":\(selfPid)}},"updatedAt":\(nowMs)}', 'nc');
            INSERT INTO journal_chat_state VALUES ('chat-c', '', \(nowMs));
            INSERT INTO journal_items VALUES ('chat-c', 1, 'message', 'assistant', 'done', \(nowMs - 20_000), '{"body":{"text":"Working reply"}}');
            """)

            let futureMs = nowMs + 3_600_000
            try execSQL(botItemsDB, """
            CREATE TABLE items (uid TEXT PRIMARY KEY, owner_bot_id TEXT, chat_id TEXT, status TEXT, title TEXT, last_activity_at INTEGER, snoozed_until INTEGER);
            INSERT INTO items VALUES ('ny-a', 'bot-1', 'chat-a', 'needs_you', 'Approve deploy?', \(nowMs), NULL);
            INSERT INTO items VALUES ('ny-b', 'bot-1', 'chat-b', 'needs_you', 'Later review', \(nowMs), \(futureMs));
            INSERT INTO items VALUES ('wk-c', 'bot-1', 'chat-c', 'working', 'Still working', \(nowMs), NULL);
            INSERT INTO items VALUES ('dn-c', 'bot-1', 'chat-c', 'done', 'Done item', \(nowMs - 5000), NULL);
            """)

            let scanner = SessionScanner(
                home: botHome,
                orcaDBPath: orcaDB,
                botItemsDBPath: botItemsDB,
                worktreeHistoryPath: botHome.appendingPathComponent("missing-wt.json").path,
                botsDir: botHome.appendingPathComponent("missing-bots"),
                botLookAroundPath: botHome.appendingPathComponent("missing-la.json").path
            )
            let sessions = scanner.scanOrca(now: now)
            let byID = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })

            if let a = byID["orca:chat-a"] {
                suite.expect(a.needsAttention, "unsnoozed bot needs_you item must set needsAttention=true even when released")
                suite.expectEqual(a.snippet, "Approve deploy?", "empty reply should fall back to needs_you title")
            } else {
                suite.expect(false, "missing orca:chat-a (needs_you with 0 turns must not be skipped)")
            }
            if let b = byID["orca:chat-b"] {
                suite.expect(!b.needsAttention, "snoozed needs_you item must not trigger attention")
            } else {
                suite.expect(false, "missing orca:chat-b")
            }
            if let c = byID["orca:chat-c"] {
                suite.expect(!c.needsAttention, "working/done items must not trigger attention")
            } else {
                suite.expect(false, "missing orca:chat-c")
            }
        }

        // MARK: 3. Squad State Machine Lifecycle
        suite.run("3.1 Priority order, working->done toast, feed dedup & duplicate ID safety") {
            let sm = SquadStateMachine()
            let t0 = Date(timeIntervalSince1970: 1_800_000_000)

            let sAttn = makeSession(id: "attn", kind: .grok, snippet: "Approve?", lastModified: t0, isLive: true, orcaBusy: true, needsAttention: true)
            let sWork = makeSession(id: "work", kind: .antigravity, snippet: "Thinking", lastModified: t0, isLive: true, orcaBusy: true)
            let sDup = makeSession(id: "work", kind: .antigravity, snippet: "Thinking", lastModified: t0, isLive: true, orcaBusy: true)
            let out1 = sm.update(sessions: [sWork, sDup, sAttn], now: t0)
            suite.expectEqual(out1.squad.map(\.id), ["attn", "work"], "priority must be attention -> working and deduped")
            suite.expectEqual(out1.toasts.count, 1, "attention entry should emit 1 toast")
            suite.expectEqual(out1.toasts.first?.isAttention, true)

            // Transition work -> done
            let sWorkDone = makeSession(id: "work", kind: .antigravity, snippet: "All set", lastModified: t0.addingTimeInterval(10), isLive: true, orcaBusy: false)
            let out2 = sm.update(sessions: [sAttn, sWorkDone], now: t0.addingTimeInterval(10))
            suite.expectEqual(out2.squad.map(\.mood), [.attention, .done], "priority must be attention -> done")
            suite.expectEqual(out2.toasts.count, 1, "completion should emit 1 toast")
            suite.expectEqual(out2.toasts.first?.isAttention, false)
            suite.expect(out2.chatFeedChanged, "completion should append to chatFeed")
            let feedCountAfterFirst = sm.chatFeed.count

            // Re-run identical busy -> done with same reply must dedup chatFeed
            _ = sm.update(sessions: [sAttn, sWork], now: t0.addingTimeInterval(15))
            let out3 = sm.update(sessions: [sAttn, sWorkDone], now: t0.addingTimeInterval(20))
            suite.expect(!out3.chatFeedChanged, "consecutive identical reply must not duplicate chatFeed entry")
            suite.expectEqual(sm.chatFeed.count, feedCountAfterFirst)
        }

        suite.run("3.2 Deterministic done ordering, 30m expiry, acknowledge & 6 unique variants") {
            let sm = SquadStateMachine()
            let t0 = Date(timeIntervalSince1970: 1_800_000_000)

            // Create 4 sessions that finish at distinct times
            let ids = ["d-a", "d-b", "d-c", "d-d"]
            let busy = ids.map { makeSession(id: $0, lastModified: t0, isLive: true, orcaBusy: true) }
            _ = sm.update(sessions: busy, now: t0)

            var current = busy
            for (idx, id) in ids.enumerated() {
                current = current.map { s in
                    s.id == id ? makeSession(id: id, snippet: "done \(idx)", lastModified: t0.addingTimeInterval(Double(idx + 1) * 10), isLive: true, orcaBusy: false) : s
                }
                _ = sm.update(sessions: current, now: t0.addingTimeInterval(Double(idx + 1) * 10))
            }

            // Re-evaluate repeatedly: order must ALWAYS be newest doneAt first
            let expectedOrder = ["d-d", "d-c", "d-b", "d-a"]
            for step in 0..<5 {
                let out = sm.update(sessions: current, now: t0.addingTimeInterval(60 + Double(step)))
                suite.expectEqual(out.squad.map(\.id), expectedOrder, "doneSessions order must be deterministic")
            }

            // 29m after d-a finished (t0 + 10): still retained; 31m after d-a finished: expired
            let at29m = sm.update(sessions: current, now: t0.addingTimeInterval(10 + 29 * 60))
            suite.expect(at29m.doneIDs.contains("d-a"), "done session must remain at 29m")
            let at31m = sm.update(sessions: current, now: t0.addingTimeInterval(10 + 31 * 60))
            suite.expect(!at31m.doneIDs.contains("d-a"), "done session must expire after 30m")

            // Acknowledge clears all remaining checkmarks
            sm.acknowledgeDone()
            let afterAck = sm.update(sessions: current, now: t0.addingTimeInterval(10 + 31 * 60))
            suite.expect(afterAck.doneIDs.isEmpty, "acknowledgeDone must clear doneSessions")

            // 6 concurrent buddies receive 6 unique variants and variantMap matches
            let sixBusy = (0..<6).map { i in makeSession(id: "same-bucket-\(i)", lastModified: t0, isLive: true, orcaBusy: true) }
            let sm6 = SquadStateMachine()
            let out6 = sm6.update(sessions: sixBusy, now: t0)
            suite.expectEqual(Set(out6.squad.map(\.variant)).count, 6, "6 concurrent buddies must get 6 unique variants")
            for b in out6.squad {
                suite.expectEqual(out6.variantMap[b.id], b.variant, "variantMap must match squad buddy variant")
            }
        }

        suite.run("3.3 30-minute deep-hide & toast suppression/dedup") {
            let sm = SquadStateMachine()
            let t0 = Date(timeIntervalSince1970: 1_800_000_000)

            let idleAt20m = [makeSession(id: "old1", lastModified: t0, isLive: false, orcaBusy: false)]
            let out20 = sm.update(sessions: idleAt20m, now: t0.addingTimeInterval(20 * 60))
            suite.expect(!out20.shouldDeepHide, "idle 20m must stay visible")

            let out31 = sm.update(sessions: idleAt20m, now: t0.addingTimeInterval(31 * 60))
            suite.expect(out31.shouldDeepHide, "idle 31m with autoHideEnabled must deep-hide")

            sm.autoHideEnabled = false
            let outDisabled = sm.update(sessions: idleAt20m, now: t0.addingTimeInterval(31 * 60))
            suite.expect(!outDisabled.shouldDeepHide, "autoHideEnabled=false must stay visible")

            sm.autoHideEnabled = true
            let wakeSession = [makeSession(id: "new1", lastModified: t0.addingTimeInterval(32 * 60), isLive: true, orcaBusy: true)]
            let outWake = sm.update(sessions: wakeSession, now: t0.addingTimeInterval(32 * 60))
            suite.expect(!outWake.shouldDeepHide, "new activity must immediately wake from deep-hide")

            // Toast suppression & dedup
            suite.expect(!sm.shouldShowToast(sessionID: "t1", isAttention: false, subtitle: "Done", isOwnerFrontmost: true),
                         "non-attention toast suppressed when owner is frontmost")
            suite.expect(sm.shouldShowToast(sessionID: "t1", isAttention: true, subtitle: "Approve", isOwnerFrontmost: true),
                         "attention toast still fires when owner is frontmost")
            suite.expect(!sm.shouldShowToast(sessionID: "t1", isAttention: true, subtitle: "Approve", isOwnerFrontmost: false),
                         "duplicate toast signature must be suppressed")
            suite.expect(sm.shouldShowToast(sessionID: "t1", isAttention: false, subtitle: "Done", isOwnerFrontmost: false),
                         "non-attention toast fires when owner is backgrounded")
        }

        // MARK: 4. Layout Geometry & Offscreen Pixel-Clipping Regression
        suite.run("4.1 LayoutGeometry bounds, margins & screen clamping (all 4 modes, 0...6)") {
            let screen = NSRect(x: 0, y: 0, width: 1470, height: 956)
            let modes: [PlacementMode] = [.leftEdge, .rightEdge, .notch, .floating]

            for mode in modes {
                for count in 0...6 {
                    let ind = LayoutGeometry.indicatorRect(
                        placement: mode,
                        squadCount: count,
                        screenFrame: screen,
                        notchWidth: 180,
                        barHeight: 32,
                        floatingOrigin: CGPoint(x: 100, y: 100)
                    )
                    let local = CGRect(origin: .zero, size: ind.size)
                    let rects = LayoutGeometry.buddyRects(placement: mode, count: count, bounds: local, edgeReveal: 1.0)
                    suite.expectEqual(rects.count, max(1, count), "\(mode) count=\(count) rect count mismatch")
                    for r in rects {
                        if mode == .leftEdge || mode == .rightEdge {
                            suite.expect(r.minY >= 8.0, "\(mode) count=\(count) top/bottom margin too small: minY=\(r.minY)")
                            suite.expect(local.maxY - r.maxY >= 8.0, "\(mode) count=\(count) maxY margin too small: \(local.maxY - r.maxY)")
                            suite.expect(r.minX >= 0.0 && r.maxX <= local.maxX,
                                         "\(mode) count=\(count) horizontal overflow at edgeReveal=1: \(r) in \(local)")
                        } else {
                            suite.expect(local.contains(r), "\(mode) count=\(count) buddy \(r) escaped \(local)")
                        }
                    }

                    let panel = LayoutGeometry.expandedPanelRect(
                        placement: mode,
                        indicatorRect: ind,
                        screenFrame: screen,
                        barHeight: 32,
                        contentHeight: 240,
                        expandedWidth: 468
                    )
                    suite.expect(screen.contains(panel), "\(mode) count=\(count) expanded panel \(panel) escaped \(screen)")

                    let toast = LayoutGeometry.toastRect(placement: mode, indicatorRect: ind, screenFrame: screen)
                    suite.expect(screen.contains(toast), "\(mode) count=\(count) toast \(toast) escaped \(screen)")
                }
            }
        }

        suite.run("4.2 Offscreen IndicatorView pixel-clipping check (count=2, 3 & idle)") {
            for count in [2, 3] {
                let ind = LayoutGeometry.indicatorRect(
                    placement: .leftEdge,
                    squadCount: count,
                    screenFrame: NSRect(x: 0, y: 0, width: 1470, height: 956),
                    notchWidth: 180,
                    barHeight: 32,
                    floatingOrigin: nil
                )
                let view = IndicatorView(frame: NSRect(origin: .zero, size: ind.size))
                view.placement = .leftEdge
                view.edgeReveal = 1.0
                view.squad = (0..<count).map { i in
                    ActiveBuddy(id: "b\(i)", kind: .antigravity, variant: i, mood: .done)
                }
                guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
                    suite.expect(false, "failed to create bitmapImageRep")
                    continue
                }
                view.cacheDisplay(in: view.bounds, to: rep)

                let w = rep.pixelsWide
                let h = rep.pixelsHigh
                var topEdgeOpaque = 0
                var bottomEdgeOpaque = 0
                for x in 0..<w {
                    if let cTop = rep.colorAt(x: x, y: 0), cTop.alphaComponent > 0.15 { topEdgeOpaque += 1 }
                    if let cBot = rep.colorAt(x: x, y: h - 1), cBot.alphaComponent > 0.15 { bottomEdgeOpaque += 1 }
                }
                suite.expectEqual(topEdgeOpaque, 0, "count=\(count) top border row must not clip buddy pixels")
                suite.expectEqual(bottomEdgeOpaque, 0, "count=\(count) bottom border row must not clip buddy pixels")

                // Verify top & bottom buddy centers actually drew visible colored pixels
                let rects = LayoutGeometry.buddyRects(placement: .leftEdge, count: count, bounds: view.bounds, edgeReveal: 1.0)
                let scaleX = CGFloat(w) / view.bounds.width
                let scaleY = CGFloat(h) / view.bounds.height
                var activeMaxChroma: CGFloat = 0
                for (bi, r) in [rects.first!, rects.last!].enumerated() {
                    var visible = 0
                    let x0 = max(0, Int(r.minX * scaleX)), x1 = min(w - 1, Int(r.maxX * scaleX))
                    let y0 = max(0, Int((view.bounds.height - r.maxY) * scaleY))
                    let y1 = min(h - 1, Int((view.bounds.height - r.minY) * scaleY))
                    for y in y0...y1 {
                        for x in x0...x1 {
                            if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), c.alphaComponent > 0.5 {
                                visible += 1
                                let chroma = max(c.redComponent, c.greenComponent, c.blueComponent) - min(c.redComponent, c.greenComponent, c.blueComponent)
                                activeMaxChroma = max(activeMaxChroma, chroma)
                            }
                        }
                    }
                    suite.expect(visible > 50, "count=\(count) buddy[\(bi)] should draw visible pixels, got \(visible)")
                }
                suite.expect(activeMaxChroma > 0.35, "count=\(count) active buddy must render vibrant color (maxChroma=\(activeMaxChroma))")
            }

            // Idle placeholder (squad.isEmpty) at edgeReveal == 1.0 must stay dimmed grayscale (sleeping, never working)
            let ind = LayoutGeometry.indicatorRect(
                placement: .leftEdge,
                squadCount: 0,
                screenFrame: NSRect(x: 0, y: 0, width: 1470, height: 956),
                notchWidth: 180,
                barHeight: 32,
                floatingOrigin: nil
            )
            let idleView = IndicatorView(frame: NSRect(origin: .zero, size: ind.size))
            idleView.placement = .leftEdge
            idleView.edgeReveal = 1.0
            idleView.squad = []
            if let rep = idleView.bitmapImageRepForCachingDisplay(in: idleView.bounds) {
                idleView.cacheDisplay(in: idleView.bounds, to: rep)
                var maxAlpha: CGFloat = 0
                var maxChroma: CGFloat = 0
                for y in 0..<rep.pixelsHigh {
                    for x in 0..<rep.pixelsWide {
                        if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), c.alphaComponent > 0.05 {
                            maxAlpha = max(maxAlpha, c.alphaComponent)
                            let chroma = max(c.redComponent, c.greenComponent, c.blueComponent) - min(c.redComponent, c.greenComponent, c.blueComponent)
                            maxChroma = max(maxChroma, chroma)
                        }
                    }
                }
                suite.expect(maxAlpha > 0.1, "idle sleeping buddy should still be faintly visible")
                suite.expect(maxAlpha < 0.65, "idle sleeping buddy must stay dimmed (alpha=\(maxAlpha))")
                suite.expect(maxChroma < 0.08, "idle sleeping buddy must be grayscale, not bright working colors (chroma=\(maxChroma))")
            } else {
                suite.expect(false, "failed to create idle bitmapImageRep")
            }
        }

        // MARK: 5. Real macOS WindowServer Desync Regression
        suite.run("5.1 WindowServer indicatorWindow resize sync after orderOut") {
            let panel = NSPanel(
                contentRect: NSRect(x: 0, y: 453, width: 46, height: 50),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.animationBehavior = .none
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.level = .statusBar
            panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
            panel.ignoresMouseEvents = true
            let content = IndicatorView(frame: NSRect(x: 0, y: 0, width: 46, height: 50))
            content.autoresizingMask = [.width, .height]
            panel.contentView = content
            panel.orderFrontRegardless()
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))

            let steps: [(hideFirst: Bool, h: CGFloat)] = [
                (true, 92),
                (false, 126),
                (true, 58),
            ]
            for (hideFirst, h) in steps {
                if hideFirst {
                    panel.orderOut(nil)
                    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.04))
                }
                let target = NSRect(x: 0, y: 478 - h / 2, width: 46, height: h)
                panel.setFrame(target, display: true)
                if hideFirst {
                    panel.orderFrontRegardless()
                }
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.06))
                if let info = cgWindowInfo(for: panel.windowNumber),
                   let bounds = info[kCGWindowBounds as String] as? [String: Any],
                   let cgW = (bounds["Width"] as? NSNumber)?.doubleValue,
                   let cgH = (bounds["Height"] as? NSNumber)?.doubleValue {
                    suite.expectEqual(Int(cgW), Int(target.width), "CG width mismatch at h=\(Int(h))")
                    suite.expectEqual(Int(cgH), Int(target.height), "CG height mismatch at h=\(Int(h))")
                } else {
                    suite.expect(false, "WindowServer info missing for panel at h=\(Int(h))")
                }
            }
            panel.close()
        }

        suite.run("5.2 WindowServer toastWindow hides offscreen cleanly") {
            let toast = NSPanel(
                contentRect: NSRect(x: -10000, y: -10000, width: 1, height: 1),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            toast.animationBehavior = .none
            toast.isOpaque = false
            toast.backgroundColor = .clear
            toast.hasShadow = true
            toast.level = .statusBar
            toast.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
            toast.ignoresMouseEvents = true
            toast.alphaValue = 1
            toast.setFrame(NSRect(x: 50, y: 454, width: 264, height: 48), display: true)
            toast.orderFrontRegardless()
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))

            // Exact hideToast() sequence
            toast.alphaValue = 0
            toast.setFrame(NSRect(x: -10000, y: -10000, width: 1, height: 1), display: false)
            toast.orderOut(nil)
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.06))

            if let info = cgWindowInfo(for: toast.windowNumber),
               let bounds = info[kCGWindowBounds as String] as? [String: Any] {
                let onscreen = (info[kCGWindowIsOnscreen as String] as? NSNumber)?.intValue ?? 0
                let cgW = (bounds["Width"] as? NSNumber)?.doubleValue ?? -1
                let cgH = (bounds["Height"] as? NSNumber)?.doubleValue ?? -1
                suite.expectEqual(onscreen, 0, "hidden toastWindow must not remain onscreen")
                suite.expectEqual(Int(cgW), 1, "hidden toastWindow width must shrink to 1")
                suite.expectEqual(Int(cgH), 1, "hidden toastWindow height must shrink to 1")
            } else {
                suite.expect(false, "WindowServer info missing for toastWindow")
            }
            toast.close()
        }

        // MARK: 6. Panel UI Layout & Edge-Panel Consistency
        suite.run("6.1 SessionListController activeOnly vs doneSessionIDs, resting chip & truncation") {
            let ctrl = SessionListController()
            _ = ctrl.view // trigger loadView()
            let now = Date()
            let active = makeSession(
                id: "s-active",
                kind: .antigravity,
                title: "very-long-workspace-name-exceeding-limit-test",
                snippet: "Working reply",
                prompt: "A very long session title that should truncate nicely before pushing time label off screen",
                lastModified: now,
                isLive: true,
                orcaBusy: true
            )
            let done10m = makeSession(
                id: "s-10m",
                kind: .codex,
                title: "short-ws",
                snippet: "Finished 10m ago",
                prompt: "Old completed task",
                lastModified: now.addingTimeInterval(-10 * 60),
                isLive: true,
                orcaBusy: false
            )

            // When s-10m is in doneSessionIDs, it MUST stay in main feed (no contradiction with edge green check)
            ctrl.panelMode = .activeOnly
            ctrl.doneSessionIDs = ["s-10m"]
            ctrl.sessions = [active, done10m]
            ctrl.view.layoutSubtreeIfNeeded()

            let mainLabelsWithDone = findSubviews(of: NSTextField.self, in: ctrl.debugFeedStack).map(\.stringValue)
            suite.expect(mainLabelsWithDone.contains("Finished 10m ago"),
                         "unacknowledged done session must appear in main feed")
            let outerLabelsWithDone = findSubviews(of: NSTextField.self, in: ctrl.debugOuterStack).map(\.stringValue)
            suite.expect(!outerLabelsWithDone.contains("休息区"),
                         "休息区 should not show s-10m while it is in main feed")

            // Verify workspace box cap <= 140pt and senderLine fits <= maxBubbleW (390pt)
            let allFields = findSubviews(of: NSTextField.self, in: ctrl.debugFeedStack)
            if let wsLbl = allFields.first(where: { $0.stringValue == "very-long-workspace-name-exceeding-limit-test" }),
               let wsBox = wsLbl.superview,
               let senderLine = wsBox.superview as? NSStackView {
                suite.expect(wsBox.frame.width <= 140.5, "wsBox width must be capped at <= 140pt, got \(wsBox.frame.width)")
                suite.expect(senderLine.frame.width <= 390.5, "senderLine must fit inside maxBubbleW (390pt), got \(senderLine.frame.width)")
            } else {
                suite.expect(false, "could not locate wsLbl/wsBox/senderLine")
            }

            // Clearing doneSessionIDs moves 10m-old session into compact 休息区 chip (<= 160pt)
            ctrl.doneSessionIDs = []
            ctrl.view.layoutSubtreeIfNeeded()
            let outerFieldsAfter = findSubviews(of: NSTextField.self, in: ctrl.debugOuterStack)
            suite.expect(outerFieldsAfter.contains { $0.stringValue == "休息区" },
                         "clearing doneSessionIDs must move 10m-old session to 休息区")
            if let restLbl = outerFieldsAfter.first(where: { $0.stringValue == "休息区" }),
               let restRow = restLbl.superview as? NSStackView {
                let chips = restRow.arrangedSubviews.compactMap { $0 as? NSStackView }
                suite.expectEqual(chips.count, 1, "expected 1 resting chip")
                if let chip = chips.first {
                    suite.expect(chip.frame.width <= 160.0, "resting chip width must stay compact (<=160pt), got \(chip.frame.width)")
                }
            }
        }

        suite.run("6.2 SessionListController chatFeed hides 休息区 and caps scrollView <= 340pt") {
            let ctrl = SessionListController()
            _ = ctrl.view
            ctrl.panelMode = .chatFeed
            let now = Date()
            ctrl.chatFeed = (0..<15).map { i in
                ChatFeedEntry(
                    id: "f-\(i)",
                    sessionID: "s-\(i)",
                    kind: .antigravity,
                    variant: i % 6,
                    workspace: "ws-\(i)",
                    sessionTitle: "Task \(i)",
                    replyText: "Completed message number \(i) with enough text to occupy normal chat bubble height.",
                    timestamp: now.addingTimeInterval(Double(-i) * 60),
                    isOrca: true
                )
            }
            ctrl.sessions = [makeSession(id: "s-old", lastModified: now.addingTimeInterval(-3600), isLive: false, orcaBusy: false)]
            ctrl.view.layoutSubtreeIfNeeded()

            let labels = findSubviews(of: NSTextField.self, in: ctrl.debugOuterStack).map(\.stringValue)
            suite.expect(!labels.contains("休息区"), "chatFeed mode must hide 休息区")
            suite.expect(ctrl.debugScrollView.frame.height <= ctrl.maxFeedHeight + 0.5,
                         "scrollView height must be capped at <= 340pt, got \(ctrl.debugScrollView.frame.height)")
        }

        suite.run("6.3 SessionListController variantOverrides sync & AppActivation.candidateBundleIDs") {
            let ctrl = SessionListController()
            _ = ctrl.view
            ctrl.panelMode = .activeOnly

            let targetID = "s-vtest"
            let overrideVariant = (BuddyArt.variant(for: targetID) + 1) % 6
            let now = Date()
            let activeTarget = makeSession(id: targetID, kind: .antigravity, title: "ws", snippet: "hi", lastModified: now, isLive: true, orcaBusy: true)

            ctrl.variantOverrides = [targetID: overrideVariant]
            ctrl.sessions = [activeTarget]
            ctrl.view.layoutSubtreeIfNeeded()

            let mainIcons = findSubviews(of: BuddyIconView.self, in: ctrl.debugFeedStack)
            suite.expectEqual(mainIcons.count, 1, "expected 1 main feed icon")
            suite.expectEqual(mainIcons.first?.variant, overrideVariant, "main feed icon must use variantOverrides")

            // Move target session into 休息区 and confirm chip icon keeps overrideVariant
            let otherActive = makeSession(id: "s-other-busy", kind: .grok, title: "ws2", snippet: "working", lastModified: now, isLive: true, orcaBusy: true)
            let restingTarget = makeSession(id: targetID, kind: .antigravity, title: "ws", snippet: "hi", lastModified: now.addingTimeInterval(-600), isLive: true, orcaBusy: false)
            ctrl.doneSessionIDs = []
            ctrl.sessions = [otherActive, restingTarget]
            ctrl.view.layoutSubtreeIfNeeded()

            let outerFields = findSubviews(of: NSTextField.self, in: ctrl.debugOuterStack)
            if let restLbl = outerFields.first(where: { $0.stringValue == "休息区" }),
               let restRow = restLbl.superview as? NSStackView,
               let chip = restRow.arrangedSubviews.compactMap({ $0 as? NSStackView }).first {
                let chipIcons = findSubviews(of: BuddyIconView.self, in: chip)
                suite.expectEqual(chipIcons.first?.variant, overrideVariant, "resting chip icon must use variantOverrides")
            } else {
                suite.expect(false, "expected 休息区 chip for resting target session")
            }

            suite.expectEqual(AppActivation.candidateBundleIDs(isOrca: true, kind: .antigravity), ["com.stablyai.orca"])
            suite.expectEqual(AppActivation.candidateBundleIDs(isOrca: false, kind: .antigravity).first, "com.google.antigravity")
            suite.expectEqual(AppActivation.candidateBundleIDs(isOrca: false, kind: .codex).first, "com.openai.codex")
            suite.expectEqual(AppActivation.candidateBundleIDs(isOrca: false, kind: .claude).first, "com.mitchellh.ghostty")
            suite.expectEqual(AppActivation.candidateBundleIDs(isOrca: false, kind: .opencode).first, "ai.opencode.desktop")
        }

        suite.run("6.4 AppActivation.orcaJumpArguments & ToastEvent/ChatFeedEntry jumpTarget propagation") {
            let botTarget = SessionJumpTarget(
                isOrca: true,
                kind: .antigravity,
                orcaSessionID: "chat-123",
                orcaWorkspaceID: "folder:abc",
                orcaBotName: "AI日报技术顾问"
            )
            suite.expectEqual(
                AppActivation.orcaJumpArguments(for: botTarget),
                ["bot", "chats", "open", "chat-123", "--bot", "AI日报技术顾问", "--focus"],
                "Bot session must use orca bot chats open --focus"
            )

            let wtID = "repo1::/tmp/demo"
            let wtTarget = SessionJumpTarget(
                isOrca: true,
                kind: .codex,
                orcaSessionID: "chat-456",
                orcaWorkspaceID: wtID,
                orcaBotName: ""
            )
            suite.expectEqual(
                AppActivation.orcaJumpArguments(for: wtTarget),
                ["worktree", "activate", "--worktree", "id:\(wtID)"],
                "Git worktree session must use orca worktree activate"
            )

            let subWsID = "repo1::/tmp/parent::workspace:sub-1"
            let subTarget = SessionJumpTarget(
                isOrca: true,
                kind: .antigravity,
                orcaSessionID: "chat-789",
                orcaWorkspaceID: subWsID,
                orcaBotName: ""
            )
            suite.expectEqual(
                AppActivation.orcaJumpArguments(for: subTarget),
                ["worktree", "activate", "--worktree", "id:\(subWsID)"],
                "Sub-workspace session must pass full workspaceId to orca worktree activate"
            )

            let folderOnly = SessionJumpTarget(
                isOrca: true,
                kind: .antigravity,
                orcaSessionID: "chat-f",
                orcaWorkspaceID: "folder:xyz",
                orcaBotName: ""
            )
            suite.expect(AppActivation.orcaJumpArguments(for: folderOnly) == nil, "non-bot folder workspace must return nil CLI args")

            let nonOrca = SessionJumpTarget(
                isOrca: false,
                kind: .codex,
                orcaSessionID: "x",
                orcaWorkspaceID: wtID,
                orcaBotName: ""
            )
            suite.expect(AppActivation.orcaJumpArguments(for: nonOrca) == nil, "non-Orca session must return nil CLI args")

            // Verify ToastEvent and ChatFeedEntry preserve jumpTarget through SquadStateMachine
            let sm = SquadStateMachine()
            let t0 = Date(timeIntervalSince1970: 1_800_000_000)

            var attnBot = makeSession(id: "orca:chat-123", kind: .antigravity, title: "AI日报技术顾问", snippet: "Approve?", lastModified: t0, isLive: true, orcaBusy: false, needsAttention: true, isOrca: true)
            attnBot.orcaSessionID = "chat-123"
            attnBot.orcaWorkspaceID = "folder:abc"
            attnBot.orcaBotName = "AI日报技术顾问"

            var busyWt = makeSession(id: "orca:chat-456", kind: .codex, title: "demo", snippet: "Working", lastModified: t0, isLive: true, orcaBusy: true, needsAttention: false, isOrca: true)
            busyWt.orcaSessionID = "chat-456"
            busyWt.orcaWorkspaceID = wtID

            let out1 = sm.update(sessions: [attnBot, busyWt], now: t0)
            suite.expectEqual(out1.toasts.first?.jumpTarget, attnBot.jumpTarget, "attention toast must preserve bot jumpTarget")

            var doneWt = busyWt
            doneWt.orcaBusy = false
            let out2 = sm.update(sessions: [attnBot, doneWt], now: t0.addingTimeInterval(5))
            suite.expectEqual(out2.toasts.first?.jumpTarget, doneWt.jumpTarget, "completion toast must preserve worktree jumpTarget")
            suite.expectEqual(sm.chatFeed.last?.jumpTarget, doneWt.jumpTarget, "ChatFeedEntry must preserve worktree jumpTarget")
        }

        // MARK: 7. Subprocess Timeout, Zombie & FD Leak Regression
        suite.run("7.1 ProcessDiscovery.run echo, timeout reap & FD leak check") {
            let disc = ProcessDiscovery()
            let echoOut = disc.run("/bin/echo", ["hello-notch"], timeout: 1.0)
            suite.expectEqual(echoOut, "hello-notch\n", "echo stdout mismatch")

            // Warm up once before measuring baseline FDs
            _ = disc.run("/bin/echo", ["warmup"], timeout: 1.0)
            let baselineFDs = openFDCount()

            let t0 = DispatchTime.now().uptimeNanoseconds
            let sleepOut = disc.run("/bin/sleep", ["10"], timeout: 0.25)
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000_000.0
            suite.expect(sleepOut == nil, "timed-out sleep must return nil")
            suite.expect(elapsed < 1.0, "timeout must return in < 1.0s, took \(elapsed)s")

            // Run 10 mixed normal + timed-out subprocesses
            for i in 0..<10 {
                if i % 3 == 0 {
                    _ = disc.run("/bin/sleep", ["5"], timeout: 0.12)
                } else {
                    let out = disc.run("/bin/echo", ["ok-\(i)"], timeout: 1.0)
                    suite.expectEqual(out, "ok-\(i)\n")
                }
            }

            let afterFDs = openFDCount()
            suite.expectEqual(afterFDs, baselineFDs, "FD count must not grow after 10 subprocess calls (baseline=\(baselineFDs), after=\(afterFDs))")

            // Verify zero lingering sleep/zombie children
            if let psOut = disc.run("/bin/ps", ["-Ao", "pid=,ppid=,stat=,comm="], timeout: 2.0) {
                let myPid = String(getpid())
                for line in psOut.split(whereSeparator: \.isNewline) {
                    let parts = line.trimmingCharacters(in: .whitespaces).split(maxSplits: 3, whereSeparator: \.isWhitespace)
                    guard parts.count == 4 else { continue }
                    let ppid = String(parts[1]), stat = String(parts[2]), comm = String(parts[3])
                    if ppid == myPid && !comm.hasSuffix("ps") {
                        suite.expect(false, "lingering child process detected: pid=\(parts[0]) stat=\(stat) comm=\(comm)")
                    }
                }
            } else {
                suite.expect(false, "failed to run ps to verify zero zombies")
            }
        }

        suite.run("7.2 ProcessDiscovery command classification & lsof parsing") {
            let disc = ProcessDiscovery()
            suite.expect(disc.isClaude("claude"), "bare claude")
            suite.expect(disc.isClaude("/Users/u/.local/bin/claude --resume"), "local bin claude")
            suite.expect(disc.isClaude("/opt/homebrew/bin/claude"), "homebrew claude")
            suite.expect(!disc.isClaude("claude-helper"), "reject claude-helper")
            suite.expect(!disc.isClaude("node server.js"), "reject node")

            suite.expect(disc.isCodex("codex"), "bare codex")
            suite.expect(disc.isCodex("/opt/homebrew/bin/codex"), "homebrew codex")
            suite.expect(disc.isCodex("/Applications/Codex.app/Contents/Resources/codex/codex"), "bundled codex")
            suite.expect(!disc.isCodex("python codex_util.py"), "reject unrelated codex arg")

            suite.expect(disc.isOpenCode("opencode"), "bare opencode")
            suite.expect(disc.isOpenCode("/Users/u/.opencode/bin/opencode"), "dot-opencode bin")
            suite.expect(disc.isOpenCode("/usr/local/bin/opencode run"), "usr/local opencode")
            suite.expect(!disc.isOpenCode("vim opencode.md"), "reject editor viewing opencode file")

            let lsofSample = """
            fcwd
            n/Users/demo/proj
            f3
            n/Users/demo/.claude/projects/-Users-demo-other/a.jsonl
            f4
            n/Users/demo/.claude/projects/-Users-demo-proj/b.jsonl
            f5
            n/Users/demo/.codex/sessions/2026/12/01/rollout-2026-12-01T10-00-00.jsonl
            f6
            n/Users/demo/.codex/sessions/2026/12/25/rollout-2026-12-25T09-30-00.jsonl
            """
            suite.expectEqual(disc.workingDirectory(from: lsofSample), "/Users/demo/proj")
            suite.expectEqual(
                disc.bestClaudeTranscript(in: lsofSample, cwd: "/Users/demo/proj"),
                "/Users/demo/.claude/projects/-Users-demo-proj/b.jsonl"
            )
            suite.expectEqual(
                disc.bestCodexTranscript(in: lsofSample),
                "/Users/demo/.codex/sessions/2026/12/25/rollout-2026-12-25T09-30-00.jsonl"
            )
        }

        print("")
        print("Summary: \(suite.passed) passed, \(suite.failed) failed")
        exit(suite.failed == 0 ? 0 : 1)
    }
}
