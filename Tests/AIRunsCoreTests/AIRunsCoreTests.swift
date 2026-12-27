import Foundation
import XCTest
@testable import AIRunsCore

final class EventParserTests: XCTestCase {
    private func line(tool: String, payload: [String: Any], env: [String: String] = [:], tty: String? = nil,
                      at: Date = Date(timeIntervalSince1970: 1_800_000_000)) -> Data {
        let data = try! JSONSerialization.data(withJSONObject: payload)
        return HookRecord.makeLine(tool: tool, payload: data, environment: env, tty: tty, receivedAt: at)
    }

    func testClaudePromptSubmit() throws {
        let data = line(tool: "claude-code",
                        payload: ["session_id": "abc", "hook_event_name": "UserPromptSubmit",
                                  "prompt": "Refactor the login flow", "cwd": "/Users/me/web-app"],
                        env: ["TERM_PROGRAM": "iTerm.app", "ITERM_SESSION_ID": "w0t1p0:XYZ", "HOME": "/x"],
                        tty: "/dev/ttys004")
        let event = try XCTUnwrap(EventParser.parse(line: data))
        XCTAssertEqual(event.tool, .claudeCode)
        XCTAssertEqual(event.kind, .promptStart)
        XCTAssertEqual(event.sessionId, "abc")
        XCTAssertEqual(event.prompt, "Refactor the login flow")
        XCTAssertEqual(event.cwd, "/Users/me/web-app")
        XCTAssertEqual(event.terminal.itermSessionId, "w0t1p0:XYZ")
        XCTAssertEqual(event.terminal.tty, "/dev/ttys004")
        XCTAssertEqual(event.terminal.appName, "iTerm2")
        XCTAssertEqual(event.at, Date(timeIntervalSince1970: 1_800_000_000))
    }

    func testTheEventLogKeepsOnlyTheTerminalVariablesItNeeds() throws {
        // Hooks run with the agent's whole environment, keys and tokens included.
        let data = line(tool: "codex", payload: ["session_id": "s1", "hook_event_name": "Stop"],
                        env: ["TERM_PROGRAM": "Apple_Terminal", "TERM_SESSION_ID": "", "HOME": "/Users/me",
                              "OPENAI_API_KEY": "sk-example-not-a-key", "GITHUB_TOKEN": "ghp_example"])
        let record = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(record["env"] as? [String: String], ["TERM_PROGRAM": "Apple_Terminal"],
                       "only the listed variables, and not when empty")
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("sk-example") || text.contains("ghp_example") || text.contains("/Users/me"))
        XCTAssertNil(record["tty"], "no terminal, no tty field")
    }

    func testCodexStopCarriesLastMessage() throws {
        let data = line(tool: "codex", payload: ["session_id": "s1", "hook_event_name": "Stop", "turn_id": "t1",
                                                 "last_assistant_message": "Done. Want tests too?",
                                                 "stop_hook_active": false])
        let event = try XCTUnwrap(EventParser.parse(line: data))
        XCTAssertEqual(event.tool, .codex)
        XCTAssertEqual(event.kind, .turnEnd)
        XCTAssertEqual(event.lastMessage, "Done. Want tests too?")
    }

    func testStopWithRunningBackgroundTaskKeepsWorking() throws {
        let data = line(tool: "claude-code", payload: [
            "session_id": "a", "hook_event_name": "Stop", "last_assistant_message": "Tests still running.",
            "background_tasks": [["id": "b1", "status": "running", "type": "shell"],
                                 ["id": "b2", "status": "completed", "type": "shell"]],
        ])
        let event = try XCTUnwrap(EventParser.parse(line: data))
        XCTAssertEqual(event.backgroundTasks, 1)
        var store = SessionStore()
        store.apply(event)
        let session = try XCTUnwrap(store.sessions["claude-code:a"])
        XCTAssertEqual(session.state, .working)
        XCTAssertTrue(session.isInBackground)
        XCTAssertEqual(store.needsUserCount, 0)
    }

    func testPermissionRequestUsesCommand() throws {
        let data = line(tool: "codex", payload: ["session_id": "s1", "hook_event_name": "PermissionRequest",
                                                 "tool_name": "Bash", "tool_input": ["command": "prisma migrate deploy"]])
        let event = try XCTUnwrap(EventParser.parse(line: data))
        XCTAssertEqual(event.kind, .needsApproval)
        XCTAssertEqual(event.approvalDetail, "prisma migrate deploy")
    }

    func testPermissionRequestWithoutACommandNamesTheToolAndFile() throws {
        let edit = line(tool: "claude-code", payload: ["session_id": "a", "hook_event_name": "PermissionRequest",
                                                       "tool_name": "Write", "tool_input": ["file_path": "/w/app/.env.example"]])
        XCTAssertEqual(try XCTUnwrap(EventParser.parse(line: edit)).approvalDetail, "Write /w/app/.env.example")
        let emptyCommand = line(tool: "codex", payload: ["session_id": "s1", "hook_event_name": "PermissionRequest",
                                                         "tool_name": "Bash", "tool_input": ["command": ""]])
        XCTAssertEqual(try XCTUnwrap(EventParser.parse(line: emptyCommand)).approvalDetail, "Bash")
        let bare = line(tool: "claude-code", payload: ["session_id": "a", "hook_event_name": "PermissionRequest",
                                                       "tool_name": "WebFetch"])
        XCTAssertEqual(try XCTUnwrap(EventParser.parse(line: bare)).approvalDetail, "WebFetch")
        let nothing = line(tool: "claude-code", payload: ["session_id": "a", "hook_event_name": "PermissionRequest"])
        let event = try XCTUnwrap(EventParser.parse(line: nothing))
        XCTAssertEqual(event.kind, .needsApproval, "an approval without details is still an approval")
        XCTAssertNil(event.approvalDetail)
    }

    func testOnlyPermissionNotificationsCount() {
        let idle = line(tool: "claude-code", payload: ["session_id": "a", "hook_event_name": "Notification",
                                                       "notification_type": "idle_prompt", "message": "Waiting"])
        XCTAssertNil(EventParser.parse(line: idle))
        let permission = line(tool: "claude-code", payload: ["session_id": "a", "hook_event_name": "Notification",
                                                             "notification_type": "permission_prompt",
                                                             "message": "Claude needs your permission to use Bash"])
        XCTAssertEqual(EventParser.parse(line: permission)?.kind, .needsApproval)
        XCTAssertEqual(EventParser.parse(line: permission)?.approvalDetail, "Claude needs your permission to use Bash")
    }

    func testRejectsUnknownToolsAndGarbage() {
        XCTAssertNil(EventParser.parse(line: line(tool: "other", payload: ["session_id": "a", "hook_event_name": "Stop"])))
        XCTAssertNil(EventParser.parse(line: Data("not json".utf8)))
        XCTAssertNil(EventParser.parse(line: line(tool: "codex", payload: ["hook_event_name": "Stop"])))
    }

    func testNonJSONPayloadIsKeptRaw() throws {
        let data = HookRecord.makeLine(tool: "codex", payload: Data("oops".utf8), environment: [:], tty: nil)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual((object["payload"] as? [String: Any])?["raw"] as? String, "oops")
    }
}

final class SessionStoreTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func event(_ kind: EventKind, _ id: String = "s1", tool: AgentTool = .claudeCode, minutes: Double,
                       prompt: String? = nil, last: String? = nil) -> AgentEvent {
        AgentEvent(tool: tool, kind: kind, sessionId: id, at: t0.addingTimeInterval(minutes * 60), prompt: prompt,
                   lastMessage: last, cwd: "/Users/me/web-app")
    }

    func testLifecycle() throws {
        var store = SessionStore()
        store.apply(event(.promptStart, minutes: 0, prompt: "Refactor login"))
        var session = try XCTUnwrap(store.sessions["claude-code:s1"])
        XCTAssertEqual(session.state, .working)
        XCTAssertEqual(session.title, "Refactor login")
        XCTAssertEqual(session.project, "web-app")

        store.apply(event(.needsApproval, minutes: 5))
        XCTAssertEqual(store.sessions["claude-code:s1"]?.state, .needsApproval)

        store.apply(event(.toolActivity, minutes: 6))
        XCTAssertEqual(store.sessions["claude-code:s1"]?.state, .working)

        store.apply(event(.turnEnd, minutes: 10, last: "All done. Add tests?"))
        session = try XCTUnwrap(store.sessions["claude-code:s1"])
        XCTAssertEqual(session.state, .yourTurn)
        XCTAssertEqual(session.waitingSince, t0.addingTimeInterval(600))
        XCTAssertEqual(session.lastMessage, "All done. Add tests?")

        // Replying starts a new turn on the same session, title unchanged.
        store.apply(event(.promptStart, minutes: 12, prompt: "yes please"))
        session = try XCTUnwrap(store.sessions["claude-code:s1"])
        XCTAssertEqual(session.state, .working)
        XCTAssertEqual(session.title, "Refactor login")
        XCTAssertNil(session.waitingSince)

        store.apply(event(.sessionEnd, minutes: 20))
        XCTAssertTrue(store.sessions.isEmpty)
    }

    func testToolActivityCreatesWorkingSessionForUnseenSession() throws {
        // A session that started before the hooks were installed.
        var store = SessionStore()
        store.apply(event(.toolActivity, minutes: 0))
        let session = try XCTUnwrap(store.sessions["claude-code:s1"])
        XCTAssertEqual(session.state, .working)
        XCTAssertTrue(session.hasGenericTitle)
        XCTAssertEqual(session.project, "web-app")
    }

    func testStopWithoutPromptCreatesSession() {
        var store = SessionStore()
        store.apply(event(.turnEnd, tool: .codex, minutes: 0, last: "Finished"))
        XCTAssertEqual(store.sessions["codex:s1"]?.title, "Codex session")
        XCTAssertEqual(store.sessions["codex:s1"]?.state, .yourTurn)
    }

    func testOrderingPutsLongestWaitingFirst() {
        var store = SessionStore()
        store.apply(event(.promptStart, "working", minutes: 0, prompt: "w"))
        store.apply(event(.promptStart, "turnLate", minutes: 0, prompt: "a"))
        store.apply(event(.turnEnd, "turnLate", minutes: 30))
        store.apply(event(.promptStart, "turnEarly", minutes: 0, prompt: "b"))
        store.apply(event(.turnEnd, "turnEarly", minutes: 10))
        store.apply(event(.promptStart, "approval", minutes: 0, prompt: "c"))
        store.apply(event(.needsApproval, "approval", minutes: 40))
        XCTAssertEqual(store.ordered().map(\.sessionId), ["approval", "turnEarly", "turnLate", "working"])
        XCTAssertEqual(store.needsUserCount, 3)
        XCTAssertEqual(store.workingCount, 1)
    }

    func testResolveRenameAndPrune() {
        var store = SessionStore()
        store.apply(event(.promptStart, "a", minutes: 0, prompt: "x"))
        store.apply(event(.promptStart, "b", minutes: 0, prompt: "y"))
        store.rename(id: "claude-code:a", to: "  New name ")
        XCTAssertEqual(store.sessions["claude-code:a"]?.title, "New name")
        store.resolve(id: "claude-code:a")
        XCTAssertNil(store.sessions["claude-code:a"])
        store.pruneStale(now: t0.addingTimeInterval(25 * 3600))
        XCTAssertTrue(store.sessions.isEmpty)
    }

    func testQuietSession() throws {
        var store = SessionStore()
        store.apply(event(.promptStart, minutes: 0, prompt: "x"))
        let session = try XCTUnwrap(store.sessions["claude-code:s1"])
        XCTAssertFalse(session.isQuiet(now: t0.addingTimeInterval(10 * 60)))
        XCTAssertTrue(session.isQuiet(now: t0.addingTimeInterval(31 * 60)))
    }

    func testCodable() throws {
        var store = SessionStore()
        store.apply(event(.promptStart, minutes: 0, prompt: "x"))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        try JSONFile.save(store, to: url)
        XCTAssertEqual(JSONFile.load(SessionStore.self, from: url), store)
    }
}

final class TextUtilsTests: XCTestCase {
    func testTitleCleansPrompt() {
        XCTAssertEqual(TextUtils.title(fromPrompt: "  Fix   the\nbug ```let x = 1``` please "), "Fix the bug please")
        XCTAssertEqual(TextUtils.plainText("Push `notes.md` so **both** see [it](https://example.com)"),
                       "Push notes.md so both see it")
        XCTAssertEqual(TextUtils.plainText("## Done\n> fixed snake_case in *.swift"), "Done\nfixed snake_case in *.swift")
        XCTAssertEqual(TextUtils.preview(of: "Found **about 12 GB** in `~/Library`"), "Found about 12 GB in ~/Library")
        XCTAssertEqual(TextUtils.title(fromPrompt: "   "), "Untitled session")
        let long = String(repeating: "word ", count: 30)
        XCTAssertTrue(TextUtils.title(fromPrompt: long).hasSuffix("…"))
        XCTAssertLessThanOrEqual(TextUtils.title(fromPrompt: long).count, 49)
    }

    func testAPreviewIsTheReplyOnOneLineFromItsStart() {
        let reply = "Fixed the login bug.\n\n- Added a test\n- Ran the suite\n\nShall I open a PR?"
        XCTAssertEqual(TextUtils.preview(of: reply),
                       "Fixed the login bug. - Added a test - Ran the suite Shall I open a PR?")
        XCTAssertEqual(TextUtils.preview(of: reply, limit: 30), "Fixed the login bug. - Added a…")
        XCTAssertNil(TextUtils.preview(of: " \n\t "))
        XCTAssertNil(TextUtils.preview(of: nil))
    }

    func testCleanPromptRemovesInjectedTags() {
        XCTAssertEqual(TextUtils.cleanPrompt("<system-reminder>ctx</system-reminder>\n<ide_opened_file path=\"a\">x</ide_opened_file> Fix the login bug"),
                       "Fix the login bug")
        XCTAssertNil(TextUtils.cleanPrompt("<task-notification><status>done</status></task-notification>"))
        XCTAssertEqual(TextUtils.title(fromPrompt: "<command-name>/clear</command-name>"), "Untitled session")
    }

    func testPlainTextKeepsCodeSpansAsWritten() {
        XCTAssertEqual(TextUtils.plainText("Run `a**b` and **go**"), "Run a**b and go")
        XCTAssertEqual(TextUtils.plainText("Opened [`Foo.swift`](/x/Foo.swift) for **you**"), "Opened Foo.swift for you")
        XCTAssertEqual(TextUtils.plainText("it`s **ok**"), "its ok")
        XCTAssertEqual(TextUtils.plainText("`**` then **bold** then `x**`"), "** then bold then x**")
    }

    func testTruncateCutsAtAWordWhenOneIsNearTheLimit() {
        XCTAssertEqual(TextUtils.truncate("short", limit: 10), "short")
        XCTAssertEqual(TextUtils.truncate("exactly10!", limit: 10), "exactly10!")
        XCTAssertEqual(TextUtils.truncate("alpha beta gamma delta", limit: 12), "alpha beta…")
        // No space in the second half of the cut: cut mid-word instead of losing most of it.
        XCTAssertEqual(TextUtils.truncate("ab cdefghijkl", limit: 8), "ab cdefg…")
        XCTAssertEqual(TextUtils.truncate("abcdefghijklmnop", limit: 5), "abcde…")
        // Counts characters, not bytes.
        XCTAssertEqual(TextUtils.truncate("改好了要不要加测试", limit: 9), "改好了要不要加测试")
        XCTAssertEqual(TextUtils.truncate("改好了要不要加测试", limit: 3), "改好了…")
    }

    func testTruncateKeepsAWordThatEndsExactlyAtTheLimit() {
        // The cut falls between two words, so no word is cut in half and none has to go.
        XCTAssertEqual(TextUtils.truncate("alpha beta gamma delta", limit: 16), "alpha beta gamma…")
        XCTAssertEqual(TextUtils.truncate("Fix the login bug\nthen ship", limit: 17), "Fix the login bug…")
        XCTAssertEqual(TextUtils.title(fromPrompt: "Rename the settings window and move the Help tab to the end"),
                       "Rename the settings window and move the Help tab…")
        // A cut right after a space still ends at the word before it.
        XCTAssertEqual(TextUtils.truncate("alpha beta gamma delta", limit: 11), "alpha beta…")
        XCTAssertEqual(TextUtils.truncate("alpha beta  gamma", limit: 11), "alpha beta…")
    }

    func testProjectNameIsTheLastFolder() {
        XCTAssertEqual(TextUtils.projectName(fromPath: nil), "")
        XCTAssertEqual(TextUtils.projectName(fromPath: ""), "")
        XCTAssertEqual(TextUtils.projectName(fromPath: "/Users/someone/ai-runs"), "ai-runs")
        XCTAssertEqual(TextUtils.projectName(fromPath: "/Users/someone/ai-runs/"), "ai-runs")
    }

    func testGenericTitleIsReplacedByLaterPrompt() throws {
        var store = SessionStore()
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        store.apply(AgentEvent(tool: .claudeCode, kind: .turnEnd, sessionId: "s", at: t))
        store.apply(AgentEvent(tool: .claudeCode, kind: .promptStart, sessionId: "s", at: t, prompt: "<x>noise</x>"))
        XCTAssertEqual(store.sessions["claude-code:s"]?.title, "Claude Code session")
        store.apply(AgentEvent(tool: .claudeCode, kind: .promptStart, sessionId: "s", at: t, prompt: "Add export to PDF"))
        XCTAssertEqual(store.sessions["claude-code:s"]?.title, "Add export to PDF")
        store.apply(AgentEvent(tool: .claudeCode, kind: .promptStart, sessionId: "s", at: t, prompt: "something else"))
        XCTAssertEqual(store.sessions["claude-code:s"]?.title, "Add export to PDF")
    }

    func testUserRenameIsNotOverwrittenBySuggestions() {
        var store = SessionStore()
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        store.apply(AgentEvent(tool: .codex, kind: .promptStart, sessionId: "s", at: t, prompt: "<wake reason=\"mention\"> fix flaky test",
                               transcriptPath: "/x/rollout.jsonl"))
        XCTAssertEqual(store.sessions["codex:s"]?.title, "fix flaky test")
        XCTAssertEqual(store.sessions["codex:s"]?.firstPrompt, "fix flaky test")
        store.setSuggestedTitle(id: "codex:s", to: "Flaky test fix")
        XCTAssertEqual(store.sessions["codex:s"]?.title, "Flaky test fix")
        store.rename(id: "codex:s", to: "Mine")
        store.setSuggestedTitle(id: "codex:s", to: "Something else")
        XCTAssertEqual(store.sessions["codex:s"]?.title, "Mine")
    }

    func testLastQuestion() {
        XCTAssertEqual(TextUtils.lastQuestion(in: "Done. I updated 6 files. Want me to add tests next?"),
                       "Want me to add tests next?")
        XCTAssertNil(TextUtils.lastQuestion(in: "All done."))
        XCTAssertEqual(TextUtils.lastQuestion(in: "改好了。要不要加测试？"), "要不要加测试？")
    }

    func testLastQuestionKeepsFileNamesVersionsAndLinksWhole() {
        XCTAssertEqual(TextUtils.lastQuestion(in: "Tests pass. Should I update README.md?"),
                       "Should I update README.md?")
        XCTAssertEqual(TextUtils.lastQuestion(in: "Built it. Tag this as v1.2.0 or wait?"),
                       "Tag this as v1.2.0 or wait?")
        XCTAssertEqual(TextUtils.lastQuestion(in: "Is https://example.com/a?b=1 the right page? I can open it."),
                       "Is https://example.com/a?b=1 the right page?")
        // Half-width marks in Chinese text still end a sentence.
        XCTAssertEqual(TextUtils.lastQuestion(in: "改好了.要不要加测试?好的"), "要不要加测试?")
    }

    func testSentencesEndAtMarksLineBreaksAndClosingBrackets() {
        XCTAssertEqual(TextUtils.splitSentences("One. Two!  Three?\nFour"), ["One.", "Two!", "Three?", "Four"])
        XCTAssertEqual(TextUtils.splitSentences("Ready (push?) Yes."), ["Ready (push?", ") Yes."])
        XCTAssertEqual(TextUtils.splitSentences("Node.js 22.1 runs main.swift."), ["Node.js 22.1 runs main.swift."])
        XCTAssertEqual(TextUtils.splitSentences(" \n "), [])
    }

    func testDurations() {
        XCTAssertEqual(TextUtils.duration(20), "now")
        XCTAssertEqual(TextUtils.duration(9 * 60), "9m")
        XCTAssertEqual(TextUtils.duration(65 * 60), "1h 05m")
        XCTAssertEqual(TextUtils.duration(50 * 3600), "2d 2h")
        XCTAssertEqual(TextUtils.age(5 * 3600), "5h")
        XCTAssertEqual(TextUtils.age(80 * 3600), "3d")
    }
}

final class PinBoardTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testGroupsAndStaleCards() {
        var board = PinBoard()
        board.add(PinCard(title: "Fresh idea", createdAt: now.addingTimeInterval(-3600)))
        board.add(PinCard(title: "Login", group: "web-app", createdAt: now.addingTimeInterval(-7200)))
        board.add(PinCard(title: "Old", group: "web-app", createdAt: now.addingTimeInterval(-4 * 24 * 3600)))
        let groups = board.groups(now: now)
        XCTAssertEqual(groups.map(\.name), ["Inbox", "web-app"])
        XCTAssertEqual(groups[1].cards.map(\.title), ["Login"])
        XCTAssertEqual(board.staleCards(now: now).map(\.title), ["Old"])

        let old = board.staleCards(now: now)[0]
        board.touch(id: old.id, now: now)
        XCTAssertTrue(board.staleCards(now: now).isEmpty)

        board.archive(id: old.id)
        XCTAssertNil(board.card(id: old.id))
        XCTAssertEqual(board.archived.first?.title, "Old")
    }

    func testPinSessionSuggestsNextStepAndDoesNotDuplicate() {
        var store = SessionStore()
        store.apply(AgentEvent(tool: .claudeCode, kind: .promptStart, sessionId: "s", at: now, prompt: "Refactor login",
                               cwd: "/Users/me/web-app"))
        store.apply(AgentEvent(tool: .claudeCode, kind: .turnEnd, sessionId: "s", at: now,
                               lastMessage: "Split auth into hooks. Want me to add tests next?"))
        let session = store.sessions["claude-code:s"]!
        var board = PinBoard()
        let card = board.pin(session: session, now: now)
        XCTAssertEqual(card.title, "Refactor login")
        XCTAssertEqual(card.group, "web-app")
        XCTAssertEqual(card.next, "Want me to add tests next?")
        XCTAssertTrue(card.nextIsSuggested)
        board.pin(session: session, now: now)
        XCTAssertEqual(board.cards.count, 1)
    }

    func testUpdateClearsSuggestionFlag() {
        var board = PinBoard()
        let card = PinCard(title: "x", next: "Suggested?", nextIsSuggested: true)
        board.add(card)
        board.update(id: card.id, next: "My own step", group: "  ")
        XCTAssertEqual(board.card(id: card.id)?.next, "My own step")
        XCTAssertEqual(board.card(id: card.id)?.nextIsSuggested, false)
        XCTAssertEqual(board.card(id: card.id)?.group, "Inbox")
    }

    func testHandoff() {
        let card = PinCard(title: "Pricing copy", next: "Pick a version", excerpt: "Lead with the free tier.")
        let text = PinBoard.handoff(for: card)
        XCTAssertTrue(text.contains("Pricing copy"))
        XCTAssertTrue(text.contains("Lead with the free tier."))
        XCTAssertTrue(text.contains("Next step: Pick a version"))
    }
}

final class TranscriptReaderTests: XCTestCase {
    private func write(_ lines: [[String: Any]]) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jsonl")
        let text = try lines.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
            .joined(separator: "\n")
        try Data(text.utf8).write(to: url)
        return url
    }

    func testClaudeTranscriptSkipsMetaAndCommands() throws {
        let url = try write([
            ["type": "summary", "summary": "x"],
            ["type": "user", "isMeta": true, "message": ["role": "user", "content": "Caveat: local commands"]],
            ["type": "user", "message": ["role": "user", "content": "<command-name>/clear</command-name>"]],
            ["type": "user", "message": ["role": "user", "content": [["type": "text", "text": "<ide_selection>code</ide_selection>"],
                                                                     ["type": "text", "text": "Add dark mode to settings"]]]],
            ["type": "user", "message": ["role": "user", "content": "second prompt"]],
        ])
        XCTAssertEqual(TranscriptReader.firstUserPrompt(at: url), "Add dark mode to settings")
    }

    func testCodexRollout() throws {
        let url = try write([
            ["type": "session_meta", "payload": ["id": "x"]],
            ["type": "response_item", "payload": ["type": "message", "role": "user",
                                                  "content": [["type": "input_text", "text": "<environment_context>cwd</environment_context>"]]]],
            ["type": "response_item", "payload": ["type": "message", "role": "user",
                                                  "content": [["type": "input_text", "text": "Write tests for the parser"]]]],
        ])
        XCTAssertEqual(TranscriptReader.firstUserPrompt(at: url), "Write tests for the parser")
    }

    func testToolTitleTakesTheLatestSummary() throws {
        let url = try write([
            ["type": "summary", "summary": "Old name"],
            ["type": "user", "message": ["role": "user", "content": "hi"]],
            ["type": "summary", "summary": "Login refactor"],
        ])
        XCTAssertEqual(TranscriptReader.toolTitle(at: url), "Login refactor")
    }

    func testALongTranscriptIsReadOnlyAtItsStartAndEnd() throws {
        let filler = (1...20).map { ["type": "user", "message": ["role": "user", "content": "Filler line \($0) of a long run"]] as [String: Any] }
        // The newest title sits at the end; the middle is never read.
        let renamed = try write([["type": "summary", "summary": "Early name"]] + filler
                                + [["type": "summary", "summary": "Middle name"]] + filler
                                + [["type": "custom-title", "customTitle": "Chosen name"]])
        XCTAssertEqual(TranscriptReader.toolTitle(at: renamed, window: 200), "Chosen name")
        // Nothing at the end: the title from the start stands, even though a newer one is in the middle.
        let quietEnd = try write([["type": "summary", "summary": "Early name"]] + filler
                                 + [["type": "summary", "summary": "Middle name"]] + filler)
        XCTAssertEqual(TranscriptReader.toolTitle(at: quietEnd, window: 200), "Early name")
        // Under two windows long: read whole.
        let short = try write([["type": "summary", "summary": "Early name"]] + filler.prefix(3)
                              + [["type": "summary", "summary": "Late name"]])
        XCTAssertEqual(TranscriptReader.toolTitle(at: short, window: 200), "Late name")
    }

    func testATitleAcrossTheMiddleOfAShortTranscriptIsFound() throws {
        let filler = (1...4).map { ["type": "user", "message": ["role": "user", "content": "Filler line \($0) of a long run"]] as [String: Any] }
        // 421 bytes; the title line takes bytes 206–257, across the 230-byte window.
        let url = try write([["type": "summary", "summary": "Early name"]] + filler.prefix(2)
                            + [["type": "custom-title", "customTitle": "Chosen name"]] + filler.suffix(2))
        XCTAssertEqual(TranscriptReader.toolTitle(at: url, window: 230), "Chosen name")
    }

    func testMissingFile() {
        XCTAssertNil(TranscriptReader.firstUserPrompt(at: URL(fileURLWithPath: "/nonexistent/file.jsonl")))
    }
}

final class EventLogTests: XCTestCase {
    func testReaderHandlesPartialLinesAndTruncation() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jsonl")
        let reader = EventLogReader(url: url)
        XCTAssertEqual(reader.readNewLines(), [])

        try EventLogWriter.append(Data("one".utf8), to: url)
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("tw".utf8))
        XCTAssertEqual(reader.readNewLines().map { String(decoding: $0, as: UTF8.self) }, ["one"])
        try handle.write(contentsOf: Data("o\n".utf8))
        try handle.close()
        XCTAssertEqual(reader.readNewLines().map { String(decoding: $0, as: UTF8.self) }, ["two"])

        try Data("three\n".utf8).write(to: url)
        XCTAssertEqual(reader.readNewLines().map { String(decoding: $0, as: UTF8.self) }, ["three"])
    }

    /// The app saves its cursor after every read. If it quits while a hook is
    /// half way through a line, the next launch must still get that line whole.
    func testCursorResumesBeforeAnUnfinishedLine() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("one\ntw".utf8).write(to: url)
        let reader = EventLogReader(url: url)
        XCTAssertEqual(reader.readNewLines(), [Data("one".utf8)])
        XCTAssertEqual(reader.offset, 6)
        XCTAssertEqual(reader.resumeOffset, 4)

        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("o\n".utf8))
        try handle.close()

        let restarted = EventLogReader(url: url, offset: reader.resumeOffset)
        XCTAssertEqual(restarted.readNewLines(), [Data("two".utf8)])
        XCTAssertEqual(restarted.resumeOffset, restarted.offset)
    }

    func testCompactionEmptiesAFullyReadLog() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        try EventLogWriter.append(Data("one".utf8), to: url)
        let reader = EventLogReader(url: url)
        XCTAssertEqual(reader.readNewLines(), [Data("one".utf8)])

        // Under the limit the log is kept.
        reader.compactIfNeeded(limit: 100)
        XCTAssertEqual(try Data(contentsOf: url), Data("one\n".utf8))
        XCTAssertEqual(reader.offset, 4)

        reader.compactIfNeeded(limit: 4)
        XCTAssertEqual(try Data(contentsOf: url), Data())
        XCTAssertEqual(reader.offset, 0)

        try EventLogWriter.append(Data("two".utf8), to: url)
        XCTAssertEqual(reader.readNewLines(), [Data("two".utf8)])
    }

    /// Compaction throws the whole file away, so it must not run while the
    /// file holds anything the reader has not handed on.
    func testCompactionWaitsForUnreadAndUnfinishedLines() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        try EventLogWriter.append(Data("one".utf8), to: url)
        let reader = EventLogReader(url: url)
        XCTAssertEqual(reader.readNewLines(), [Data("one".utf8)])

        // A hook wrote a line after the last read.
        try EventLogWriter.append(Data("two".utf8), to: url)
        reader.compactIfNeeded(limit: 1)
        XCTAssertEqual(reader.readNewLines(), [Data("two".utf8)])

        // A line is still being written.
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("thr".utf8))
        XCTAssertEqual(reader.readNewLines(), [])
        reader.compactIfNeeded(limit: 1)
        try handle.write(contentsOf: Data("ee\n".utf8))
        try handle.close()
        XCTAssertEqual(reader.readNewLines(), [Data("three".utf8)])
    }

    func testPathsHonourEnvironment() {
        let paths = AIRunsPaths(environment: ["AIRUNS_HOME": "/tmp/airuns-test"])
        XCTAssertEqual(paths.events.path, "/tmp/airuns-test/events.jsonl")
        XCTAssertEqual(paths.hookHelper.path, "/tmp/airuns-test/bin/airuns-hook")
    }
}

final class HookInstallerTests: XCTestCase {
    private var home: URL!

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home)
    }

    func testToolNotFound() {
        XCTAssertEqual(HookInstaller(home: home).status(for: .codex), .toolNotFound)
    }

    func testInstallKeepsUserHooksAndIsIdempotent() throws {
        let installer = HookInstaller(home: home)
        let claudeDir = home.appendingPathComponent(".claude")
        try FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)
        let existing: [String: Any] = [
            "model": "opus",
            "hooks": ["Stop": [["hooks": [["type": "command", "command": "afplay ping.aiff"]]]]],
        ]
        try JSONSerialization.data(withJSONObject: existing).write(to: claudeDir.appendingPathComponent("settings.json"))
        XCTAssertEqual(installer.status(for: .claudeCode), .notInstalled)

        let helper = URL(fileURLWithPath: "/Users/me/.airuns/bin/airuns-hook")
        try installer.install(tool: .claudeCode, helper: helper)
        try installer.install(tool: .claudeCode, helper: helper)
        XCTAssertEqual(installer.status(for: .claudeCode), .installed)

        let config = try installer.readConfig(for: .claudeCode)
        XCTAssertEqual(config["model"] as? String, "opus")
        let hooks = try XCTUnwrap(config["hooks"] as? [String: Any])
        let stop = try XCTUnwrap(hooks["Stop"] as? [[String: Any]])
        XCTAssertEqual(stop.count, 2, "user hook kept, ours added once")
        let notification = try XCTUnwrap(hooks["Notification"] as? [[String: Any]])
        XCTAssertEqual(notification.first?["matcher"] as? String, "permission_prompt")
        XCTAssertTrue(FileManager.default.fileExists(atPath: claudeDir.appendingPathComponent("settings.json.airuns-backup").path))

        try installer.uninstall(tool: .claudeCode)
        let after = try installer.readConfig(for: .claudeCode)
        let afterHooks = try XCTUnwrap(after["hooks"] as? [String: Any])
        XCTAssertEqual(Array(afterHooks.keys), ["Stop"])
        XCTAssertEqual(installer.status(for: .claudeCode), .notInstalled)
    }

    func testCodexInstallCreatesHooksFile() throws {
        let installer = HookInstaller(home: home)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        try installer.install(tool: .codex, helper: URL(fileURLWithPath: "/Users/my name/.airuns/bin/airuns-hook"))
        XCTAssertEqual(installer.status(for: .codex), .installed)
        let hooks = try XCTUnwrap(try installer.readConfig(for: .codex)["hooks"] as? [String: Any])
        let stop = try XCTUnwrap(hooks["Stop"] as? [[String: Any]])
        let handler = try XCTUnwrap((stop.first?["hooks"] as? [[String: Any]])?.first)
        XCTAssertEqual(handler["command"] as? String, "'/Users/my name/.airuns/bin/airuns-hook' codex")
        try installer.uninstall(tool: .codex)
        XCTAssertNil(try installer.readConfig(for: .codex)["hooks"])
    }

    func testTheBackupIsTheFileAsItWasBeforeAIRuns() throws {
        let installer = HookInstaller(home: home)
        let dir = home.appendingPathComponent(".claude")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let original = Data(#"{"model":"opus"}"#.utf8)
        try original.write(to: dir.appendingPathComponent("settings.json"))
        let helper = URL(fileURLWithPath: "/Users/me/.airuns/bin/airuns-hook")
        try installer.install(tool: .claudeCode, helper: helper)
        try installer.uninstall(tool: .claudeCode)
        try installer.install(tool: .claudeCode, helper: helper)
        // Later installs never replace it with a file that already has AI Runs in it.
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("settings.json.airuns-backup")), original)
    }

    func testAHandlerSharingAGroupWithOursIsKept() throws {
        let installer = HookInstaller(home: home)
        let dir = home.appendingPathComponent(".codex")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let shared: [String: Any] = ["hooks": ["Stop": [["hooks": [
            ["type": "command", "command": "/old/path/airuns-hook codex"],
            ["type": "command", "command": "say done"],
        ]]]]]
        try JSONSerialization.data(withJSONObject: shared).write(to: dir.appendingPathComponent("hooks.json"))
        // Only one of the events AI Runs listens to is there: an older or hand-edited setup.
        XCTAssertEqual(installer.status(for: .codex), .partiallyInstalled)

        try installer.uninstall(tool: .codex)
        let hooks = try XCTUnwrap(try installer.readConfig(for: .codex)["hooks"] as? [String: Any])
        let stop = try XCTUnwrap(hooks["Stop"] as? [[String: Any]])
        XCTAssertEqual((stop.first?["hooks"] as? [[String: Any]])?.compactMap { $0["command"] as? String }, ["say done"])
        XCTAssertEqual(installer.status(for: .codex), .notInstalled)
    }

    func testRefusesInvalidJSON() throws {
        let installer = HookInstaller(home: home)
        let dir = home.appendingPathComponent(".claude")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("{ not json".utf8).write(to: dir.appendingPathComponent("settings.json"))
        XCTAssertThrowsError(try installer.install(tool: .claudeCode, helper: URL(fileURLWithPath: "/x/airuns-hook")))
    }
}

final class ActivityTests: XCTestCase {
    func testShellCommandsInWords() {
        XCTAssertEqual(ActivityDescriber.describe(command: "cd /x && xcodebuild -scheme App build"), "Building")
        XCTAssertEqual(ActivityDescriber.describe(command: "xcodebuild -scheme App test"), "Running tests")
        XCTAssertEqual(ActivityDescriber.describe(command: "swift test 2>&1 | tail"), "Running tests")
        XCTAssertEqual(ActivityDescriber.describe(command: "cat tests/fixtures.json"), "Reading files")
        XCTAssertEqual(ActivityDescriber.describe(command: "git commit -m x"), "Committing")
        XCTAssertEqual(ActivityDescriber.describe(command: "rg TODO Sources"), "Searching the code")
        XCTAssertEqual(ActivityDescriber.describe(command: "/usr/local/bin/ffmpeg -i a.mov"), "Running ffmpeg")
    }

    func testCommandWordsComeFromCommandsNotFromQuotedText() {
        // A message that mentions a test or "make" is not a test run or a build.
        XCTAssertEqual(ActivityDescriber.describe(command: "git commit -m \"Fix flaky test in parser\""), "Committing")
        XCTAssertEqual(ActivityDescriber.describe(command: "git add -A && git commit -m 'make it faster; add a test for it'"),
                       "Committing")
        XCTAssertEqual(ActivityDescriber.describe(command: "gh pr create --title \"Add a test for holds\" --body \"x\""),
                       "Checking GitHub")
        XCTAssertEqual(ActivityDescriber.describe(command: "echo \"now run make test\" && git push"), "Pushing")
        // Quoted arguments of a real test run or build change nothing.
        XCTAssertEqual(ActivityDescriber.describe(command: "xcodebuild -scheme \"My App\" test"), "Running tests")
        XCTAssertEqual(ActivityDescriber.describe(command: "cd \"/tmp/my app\" && ./run.sh"), "Running run.sh")
        XCTAssertEqual(ActivityDescriber.describe(command: "\"/opt/my tools/lint\" Sources"), "Running a command")
    }

    func testCommandWordsSkipHereDocumentBodies() {
        let commit = """
        git commit -m "$(cat <<'EOF'
        Describe shell commands

        Run make before the test step; then push.
        EOF
        )"
        """
        XCTAssertEqual(ActivityDescriber.describe(command: commit), "Committing")
        let script = """
        python3 - <<'PY'
        rows = 3  # make test data
        PY
        """
        XCTAssertEqual(ActivityDescriber.describe(command: script), "Running a script")
    }

    func testAScriptHandedToAShellIsReadAsTheCommand() {
        XCTAssertEqual(ActivityDescriber.describe(command: "bash -lc \"swift test\""), "Running tests")
        XCTAssertEqual(ActivityDescriber.describe(command: "timeout 600 /bin/zsh -c 'cd app && npm run build'"), "Building")
        XCTAssertEqual(ActivityDescriber.describe(command: "./finish.sh -c 'all done'"), "Running finish.sh")
    }

    func testVariablesSetForACommandAreNotItsName() {
        XCTAssertEqual(ActivityDescriber.describe(command: "PORT=3000 node server.js"), "Running a script")
        XCTAssertEqual(ActivityDescriber.describe(command: "LC_ALL=C DEBUG=\"app:*\" sort names.txt"), "Running sort")
        XCTAssertEqual(ActivityDescriber.describe(command: "cd web && NODE_ENV=production ./serve.sh"), "Running serve.sh")
    }

    func testToolsInWords() {
        XCTAssertEqual(ActivityDescriber.describe(toolName: "Edit", input: ["file_path": "/a/b/PanelViews.swift"]), "Editing PanelViews.swift")
        XCTAssertEqual(ActivityDescriber.describe(toolName: "Read", input: [:]), "Reading files")
        XCTAssertEqual(ActivityDescriber.describe(toolName: "mcp__claude-code-remote__send_message", input: nil), "Using claude-code-remote")
        XCTAssertEqual(ActivityDescriber.describe(toolName: "shell", input: ["command": ["bash", "-lc", "npm test"]]), "Running tests")
        XCTAssertEqual(ActivityDescriber.describe(toolName: "apply_patch", input: ["input": "*** Begin Patch\n*** Update File: src/app.ts\n"]), "Editing app.ts")
    }

    func testProgressFromTodoWriteAndPlan() {
        let todos: [String: Any] = ["todos": [
            ["content": "Read code", "activeForm": "Reading code", "status": "completed"],
            ["content": "Build lens", "activeForm": "Building the lens", "status": "in_progress"],
            ["content": "Test", "activeForm": "Testing", "status": "pending"],
        ]]
        XCTAssertEqual(ActivityDescriber.progress(toolName: "TodoWrite", input: todos),
                       RunProgress(done: 1, total: 3, current: "Building the lens"))
        let plan: [String: Any] = ["plan": [["step": "One", "status": "completed"], ["step": "Two", "status": "pending"]]]
        XCTAssertEqual(ActivityDescriber.progress(toolName: "update_plan", input: plan)?.summary, "1/2 · Two")
        XCTAssertNil(ActivityDescriber.progress(toolName: "Bash", input: ["command": "ls"]))
        // Every source counts the same way; a current step without words is no current step.
        let wordless: [String: Any] = ["todos": [["status": "in_progress"], ["content": "Next", "status": "pending"]]]
        XCTAssertEqual(ActivityDescriber.progress(toolName: "TodoWrite", input: wordless),
                       RunProgress(done: 0, total: 2, current: nil))
        XCTAssertEqual(ActivityDescriber.progress(toolName: "mcp__ccd_turn__update_plan", input: ["items": [["status": "in_progress"]]]),
                       RunProgress(done: 0, total: 1, current: nil))
        let long = String(repeating: "step ", count: 20)
        XCTAssertEqual(ActivityDescriber.progress(toolName: "update_plan", input: ["plan": [["step": long, "status": "pending"]]])?.current,
                       TextUtils.truncate(long, limit: 60))
    }

    func testRelaySource() {
        XCTAssertEqual(TextUtils.relaySource(in: "<relay from=\"coordinator\" session=\"s1\">do it</relay>"), "coordinator")
        XCTAssertNil(TextUtils.relaySource(in: "fix the bug"))
    }

    func testRelaySourceIsReadFromTheRelayTagOnly() {
        // A relay that names no sender came from another agent, whatever its text quotes.
        XCTAssertEqual(TextUtils.relaySource(in: "<relay session=\"s1\">Put <a from=\"menu\"> on the link</relay>"),
                       "another agent")
        XCTAssertEqual(TextUtils.relaySource(in: "<relay data-from=\"x\" from=\"coordinator\">go</relay>"), "coordinator")
        // A tag whose name only starts with "relay" is not a relay.
        XCTAssertNil(TextUtils.relaySource(in: "<relay-note>kept by hand</relay-note> fix the bug"))
    }

    private func event(_ kind: EventKind, at seconds: TimeInterval, tool: AgentTool = .claudeCode,
                       activity: String? = nil, progress: RunProgress? = nil, prompt: String? = nil,
                       drivenBy: String? = nil) -> AgentEvent {
        AgentEvent(tool: tool, kind: kind, sessionId: "s1", at: Date(timeIntervalSince1970: seconds), prompt: prompt,
                   activity: activity, progress: progress, drivenBy: drivenBy)
    }

    func testStoreTracksActivityProgressAndDriver() {
        var store = SessionStore()
        XCTAssertNil(store.lastSeen(.claudeCode))
        store.apply(event(.promptStart, at: 0, prompt: "<relay from=\"coordinator\">x</relay>", drivenBy: "coordinator"))
        var session = store.sessions.values.first!
        XCTAssertEqual(session.activity, "Thinking")
        XCTAssertEqual(session.drivenBy, "coordinator")
        store.apply(event(.toolActivity, at: 5, activity: "Building", progress: RunProgress(done: 1, total: 2, current: "B")))
        session = store.sessions.values.first!
        XCTAssertEqual(session.activity, "Building")
        XCTAssertEqual(session.progress?.summary, "1/2 · B")
        store.apply(event(.turnEnd, at: 9))
        session = store.sessions.values.first!
        XCTAssertNil(session.activity)
        XCTAssertNotNil(session.progress, "unfinished plans stay")
        XCTAssertEqual(store.lastSeen(.claudeCode), Date(timeIntervalSince1970: 9))
        XCTAssertNil(store.lastSeen(.codex))
    }

    func testSettledTitleRespectsRename() {
        var store = SessionStore()
        store.apply(event(.promptStart, at: 0, prompt: "fix the login bug"))
        let id = store.sessions.keys.first!
        store.settleTitle(id: id, to: "Login bug")
        XCTAssertEqual(store.sessions[id]?.title, "Login bug")
        XCTAssertEqual(store.sessions[id]?.titleSettled, true)
        store.rename(id: id, to: "Mine")
        store.settleTitle(id: id, to: "Other")
        XCTAssertEqual(store.sessions[id]?.title, "Mine")
    }

    func testOldSessionsFileStillLoads() throws {
        let json = """
        {"sessions":{"claude-code:s1":{"tool":"claude-code","sessionId":"s1","title":"T","state":"working",
        "startedAt":0,"turnStartedAt":0,"lastEventAt":0,"terminal":{}}}}
        """
        let store = try JSONDecoder().decode(SessionStore.self, from: Data(json.utf8))
        XCTAssertEqual(store.sessions.count, 1)
        XCTAssertNil(store.lastSeen(.claudeCode))
    }

    // MARK: Claude desktop plans (mcp__ccd_turn__update_plan)

    private func planEvent(_ input: [String: Any], at seconds: TimeInterval) -> AgentEvent {
        let payload: [String: Any] = ["session_id": "s1", "hook_event_name": "PostToolUse",
                                      "tool_name": "mcp__ccd_turn__update_plan", "tool_input": input]
        let line = HookRecord.makeLine(tool: "claude-code", payload: try! JSONSerialization.data(withJSONObject: payload),
                                       environment: [:], tty: nil, receivedAt: Date(timeIntervalSince1970: seconds))
        return EventParser.parse(line: line)!
    }

    private let desktopPlan: [String: Any] = ["scope": "turn", "items": [
        ["content": "Read the code", "status": "completed"],
        ["content": "Build the lens", "status": "in_progress"],
        ["content": "Write tests", "status": "pending"],
        ["content": "Open the PR", "status": "pending"],
    ]]

    func testDesktopPlanFullList() throws {
        XCTAssertEqual(ActivityDescriber.progress(toolName: "mcp__ccd_turn__update_plan", input: desktopPlan),
                       RunProgress(done: 1, total: 4, current: "Build the lens"))
        XCTAssertEqual(ActivityDescriber.describe(toolName: "mcp__ccd_turn__update_plan", input: desktopPlan), "Updating its plan")
        let noneStarted: [String: Any] = ["items": [["content": "A", "status": "pending"], ["content": "B", "status": "pending"]]]
        XCTAssertEqual(ActivityDescriber.progress(toolName: "mcp__ccd_turn__update_plan", input: noneStarted)?.summary, "0/2 · A")
        XCTAssertNil(ActivityDescriber.progress(toolName: "mcp__ccd_turn__update_plan", input: ["advance": true]))

        let event = planEvent(desktopPlan, at: 1)
        XCTAssertEqual(event.kind, .toolActivity)
        XCTAssertEqual(event.progress, RunProgress(done: 1, total: 4, current: "Build the lens"))
        var store = SessionStore()
        store.apply(event)
        let session = try XCTUnwrap(store.sessions["claude-code:s1"])
        XCTAssertEqual(session.progress?.summary, "1/4 · Build the lens")
        XCTAssertEqual(session.planSteps?.map(\.status), ["completed", "in_progress", "pending", "pending"])
    }

    func testDesktopPlanAdvanceAfterList() throws {
        var store = SessionStore()
        store.apply(planEvent(desktopPlan, at: 1))
        let advance = planEvent(["advance": true], at: 2)
        XCTAssertEqual(advance.plan, .advance)
        XCTAssertNil(advance.progress)
        store.apply(advance)
        let session = try XCTUnwrap(store.sessions["claude-code:s1"])
        XCTAssertEqual(session.progress, RunProgress(done: 2, total: 4, current: "Write tests"))
        XCTAssertEqual(session.planSteps?.map(\.status), ["completed", "completed", "in_progress", "pending"])
    }

    func testDesktopPlanAdvanceWithNothingInProgress() {
        let steps = [PlanStep(content: "A", status: "pending"), PlanStep(content: "B", status: "pending"),
                     PlanStep(content: "C", status: "pending")]
        XCTAssertEqual(ActivityDescriber.advance(steps).map(\.status), ["completed", "in_progress", "pending"])
    }

    func testDesktopPlanAdvanceBeforeListIsIgnored() throws {
        var store = SessionStore()
        store.apply(planEvent(["advance": true], at: 1))
        let session = try XCTUnwrap(store.sessions["claude-code:s1"])
        XCTAssertNil(session.progress)
        XCTAssertNil(session.planSteps)
        XCTAssertEqual(session.activity, "Updating its plan")
    }

    func testDesktopPlanRepeatedAdvancesFinish() throws {
        var store = SessionStore()
        store.apply(planEvent(desktopPlan, at: 1))
        for second in 2...8 { store.apply(planEvent(["advance": true], at: TimeInterval(second))) }
        let session = try XCTUnwrap(store.sessions["claude-code:s1"])
        let progress = try XCTUnwrap(session.progress)
        XCTAssertEqual(progress.done, progress.total)
        XCTAssertEqual(progress.total, 4)
        XCTAssertTrue(progress.isFinished)
        XCTAssertNil(progress.current)
        // A finished plan is cleared when the turn ends, like the others.
        store.apply(event(.turnEnd, at: 9))
        XCTAssertNil(store.sessions["claude-code:s1"]?.progress)
        XCTAssertNil(store.sessions["claude-code:s1"]?.planSteps)
    }

    func testTodoWriteReplacesDesktopPlan() throws {
        var store = SessionStore()
        store.apply(planEvent(desktopPlan, at: 1))
        store.apply(event(.toolActivity, at: 2, progress: RunProgress(done: 0, total: 1, current: "X")))
        store.apply(planEvent(["advance": true], at: 3))
        let session = try XCTUnwrap(store.sessions["claude-code:s1"])
        XCTAssertEqual(session.progress, RunProgress(done: 0, total: 1, current: "X"))
        XCTAssertNil(session.planSteps)
    }

    func testSessionsFileWithoutPlanStepsStillLoads() throws {
        let json = """
        {"sessions":{"claude-code:s1":{"tool":"claude-code","sessionId":"s1","title":"T","state":"working",
        "startedAt":0,"turnStartedAt":0,"lastEventAt":0,"terminal":{},
        "progress":{"done":1,"total":3,"current":"B"}}}}
        """
        var store = try JSONDecoder().decode(SessionStore.self, from: Data(json.utf8))
        let session = try XCTUnwrap(store.sessions["claude-code:s1"])
        XCTAssertNil(session.planSteps)
        XCTAssertEqual(session.progress, RunProgress(done: 1, total: 3, current: "B"))
        // An advance on a session loaded without a list changes nothing.
        store.apply(planEvent(["advance": true], at: 1))
        XCTAssertEqual(store.sessions["claude-code:s1"]?.progress, RunProgress(done: 1, total: 3, current: "B"))

        // And the new field survives a save and load.
        store.apply(planEvent(desktopPlan, at: 2))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        try JSONFile.save(store, to: url)
        XCTAssertEqual(JSONFile.load(SessionStore.self, from: url)?.sessions["claude-code:s1"]?.planSteps?.count, 4)
    }

    func testParserFillsActivity() {
        let payload: [String: Any] = ["session_id": "s1", "hook_event_name": "PostToolUse", "tool_name": "Bash",
                                      "tool_input": ["command": "cd x && swift build"]]
        let parsed = EventParser.parse(tool: .claudeCode, payload: payload, at: Date(), terminal: TerminalContext())
        XCTAssertEqual(parsed?.activity, "Building")
    }
}

final class ClaudeDesktopIndexTests: XCTestCase {
    func testParsesOnlyWhatItNeedsAndJoinsOnCLIId() throws {
        let object: [String: Any] = ["sessionId": "local_abc", "cliSessionId": "84e0", "title": " Lens work ",
                                     "isArchived": false, "lastActivityAt": 1_700_000_000_000.0,
                                     "prompt": "private"]
        let session = try XCTUnwrap(ClaudeDesktopIndex.parse(object: object))
        XCTAssertEqual(session.title, "Lens work")
        XCTAssertEqual(session.lastActivityAt, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(ClaudeDesktopIndex.session(forCLI: "84e0", in: [session])?.sessionId, "local_abc")
        XCTAssertNil(ClaudeDesktopIndex.session(forCLI: "other", in: [session]))
        XCTAssertNil(ClaudeDesktopIndex.parse(object: ["title": "no id"]))
    }

    func testLoadsFromDiskAndFillsLinks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let dir = root.appendingPathComponent("x/y", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let json = #"{"sessionId":"local_1","cliSessionId":"c1","title":"T"}"#
        try Data(json.utf8).write(to: dir.appendingPathComponent("local_1.json"))
        try Data("{}".utf8).write(to: dir.appendingPathComponent("other.json"))
        let sessions = ClaudeDesktopIndex.load(root: root)
        XCTAssertEqual(sessions.map(\.sessionId), ["local_1"])
        XCTAssertEqual(ClaudeDesktopIndex.link(template: "claude://code/{id}?c={cli}", session: sessions[0])?.absoluteString,
                       "claude://code/local_1?c=c1")
        try? FileManager.default.removeItem(at: root)
    }
}

final class TimelineTests: XCTestCase {
    private func t(_ minutes: Double) -> Date { Date(timeIntervalSince1970: 1_800_000_000 + minutes * 60) }
    private func ev(_ kind: EventKind, _ minutes: Double, tasks: Int = 0) -> AgentEvent {
        AgentEvent(tool: .claudeCode, kind: kind, sessionId: "s1", at: t(minutes), backgroundTasks: tasks)
    }

    func testLifelineFollowsStateChanges() {
        var store = SessionStore()
        store.apply(ev(.promptStart, 0))
        store.apply(ev(.toolActivity, 5))
        store.apply(ev(.turnEnd, 10))
        store.apply(ev(.promptStart, 14))
        store.apply(ev(.turnEnd, 20, tasks: 1))
        let spans = store.lifeline(for: "claude-code:s1", now: t(25))
        XCTAssertEqual(spans.map(\.kind), [.working, .waiting, .working, .background])
        XCTAssertEqual(spans[0].end, t(10))
        XCTAssertEqual(spans[1].end, t(14))
        XCTAssertNil(spans[3].end)
    }

    /// Minutes the header chart shows as agent work in the two hours before `minutes`.
    private func workedMinutes(_ store: SessionStore, at minutes: Double) -> Double {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let stats = store.stats(now: t(minutes), calendar: calendar)
        XCTAssertEqual(stats.buckets.map(\.working).reduce(0, +), stats.toolBuckets.map(\.claude).reduce(0, +), accuracy: 0.01)
        return stats.toolBuckets.map(\.claude).reduce(0, +)
    }

    func testAFinishedSessionStopsCountingAsWork() {
        var store = SessionStore()
        store.apply(ev(.promptStart, 0))
        store.apply(AgentEvent(tool: .claudeCode, kind: .turnEnd, sessionId: "s1", at: t(10), lastMessage: "All done."))
        XCTAssertTrue(store.sessions["claude-code:s1"]?.isDone == true)
        XCTAssertEqual(workedMinutes(store, at: 60), 10, accuracy: 0.01)
    }

    func testHeldAndIgnoredWaitsDoNotCountAsWork() {
        var held = SessionStore()
        held.apply(ev(.promptStart, 0))
        held.apply(ev(.turnEnd, 10))
        XCTAssertTrue(held.hold(id: "claude-code:s1", until: t(600), at: t(20)))
        XCTAssertEqual(workedMinutes(held, at: 60), 10, accuracy: 0.01)

        var ignored = SessionStore()
        ignored.apply(ev(.promptStart, 0))
        ignored.apply(ev(.turnEnd, 10))
        ignored.setIgnored(id: "claude-code:s1", true, at: t(20))
        XCTAssertTrue(ignored.sessions["claude-code:s1"]?.isIgnored == true)
        XCTAssertEqual(workedMinutes(ignored, at: 60), 10, accuracy: 0.01)
    }

    func testBackgroundTasksStillCountAsWork() {
        var store = SessionStore()
        store.apply(ev(.promptStart, 0))
        store.apply(ev(.turnEnd, 10, tasks: 1))
        XCTAssertEqual(workedMinutes(store, at: 60), 60, accuracy: 0.01)
    }

    func testIdleTimeStaysOnTheLifelineAsBackground() {
        var store = SessionStore()
        store.apply(ev(.promptStart, 0))
        store.apply(ev(.turnEnd, 10, tasks: 1))
        XCTAssertNil(store.lifeline(for: "claude-code:s1", now: t(15)).last?.idle, "Background tasks are work")
        store.apply(AgentEvent(tool: .claudeCode, kind: .turnEnd, sessionId: "s1", at: t(20), lastMessage: "All done."))
        let spans = store.lifeline(for: "claude-code:s1", now: t(30))
        XCTAssertEqual(spans.map(\.kind), [.working, .background, .background])
        XCTAssertEqual(spans.map(\.idle), [nil, nil, true])
        XCTAssertEqual(spans[1].end, t(20))
        XCTAssertEqual(workedMinutes(store, at: 60), 20, accuracy: 0.01)
    }

    func testAnIdleStretchSavedByAnEarlierVersionEndsOnTheNextLook() {
        let id = "claude-code:s1"
        var store = SessionStore()
        store.apply(ev(.promptStart, 0))
        store.apply(AgentEvent(tool: .claudeCode, kind: .turnEnd, sessionId: "s1", at: t(10), lastMessage: "All done."))
        // As saved before idle time had a mark: one open background stretch.
        store.history = [id: [ActivitySpan(kind: .working, start: t(0), end: t(10)),
                              ActivitySpan(kind: .background, start: t(10))]]
        store.pruneStale(now: t(30))
        XCTAssertEqual(store.history?[id]?.map(\.idle), [nil, nil, true])
        XCTAssertEqual(store.history?[id]?[1].end, t(30))
        XCTAssertEqual(workedMinutes(store, at: 60), 30, accuracy: 0.01)
        store.pruneStale(now: t(40))
        XCTAssertEqual(store.history?[id]?.count, 3)
    }

    func testSpansSaveTheIdleMarkOnlyWhenSet() throws {
        let old = Data(#"{"kind":"background","start":0}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(ActivitySpan.self, from: old).idle)
        let busy = try JSONEncoder().encode(ActivitySpan(kind: .background, start: t(0)))
        XCTAssertFalse(String(decoding: busy, as: UTF8.self).contains("idle"))
        let idle = try JSONEncoder().encode(ActivitySpan(kind: .background, start: t(0), idle: true))
        XCTAssertEqual(try JSONDecoder().decode(ActivitySpan.self, from: idle).idle, true)
    }

    func testResolveClosesLifelineButKeepsHistory() {
        var store = SessionStore()
        store.apply(ev(.promptStart, 0))
        store.apply(ev(.turnEnd, 10))
        store.resolve(id: "claude-code:s1", at: t(13))
        XCTAssertTrue(store.sessions.isEmpty)
        XCTAssertEqual(store.history?["claude-code:s1"]?.last?.end, t(13))
    }

    func testCompletedWorkDurationUsesObservedWorkFromTheLatestTurn() {
        let id = "claude-code:s1"
        var store = SessionStore()
        store.apply(ev(.promptStart, 0))
        store.apply(AgentEvent(tool: .claudeCode, kind: .turnEnd, sessionId: "s1",
                               at: t(10), lastMessage: "All done."))
        store.apply(ev(.promptStart, 14))
        store.apply(ev(.needsApproval, 17))
        store.apply(ev(.toolActivity, 20))
        store.apply(ev(.turnEnd, 25, tasks: 1))
        XCTAssertNil(store.completedWorkDuration(for: id))

        store.apply(AgentEvent(tool: .claudeCode, kind: .turnEnd, sessionId: "s1",
                               at: t(42), lastMessage: "All done."))
        XCTAssertTrue(store.sessions[id]?.isDone == true)
        XCTAssertFalse(store.lifeline(for: id, now: t(200)).contains { $0.kind == .working })
        XCTAssertEqual(store.completedWorkDuration(for: id), 8 * 60)
    }

    func testCompletedWorkDurationClipsAndDeduplicatesOverlappingSpans() {
        let id = "claude-code:s1"
        var store = SessionStore()
        store.apply(ev(.promptStart, 10))
        store.apply(AgentEvent(tool: .claudeCode, kind: .turnEnd, sessionId: "s1",
                               at: t(20), lastMessage: "All done."))
        store.history = [id: [
            ActivitySpan(kind: .working, start: t(16), end: t(21)),
            ActivitySpan(kind: .working, start: t(9), end: t(17)),
            ActivitySpan(kind: .working, start: t(13), end: t(14)),
            ActivitySpan(kind: .working, start: t(22))
        ]]

        XCTAssertEqual(store.completedWorkDuration(for: id), 10 * 60)
    }

    func testCompletedWorkDurationRequiresObservedWorkDuringTheTurn() {
        let id = "claude-code:s1"
        var store = SessionStore()
        store.apply(AgentEvent(tool: .claudeCode, kind: .turnEnd, sessionId: "s1",
                               at: t(42), lastMessage: "All done."))
        XCTAssertTrue(store.sessions[id]?.isDone == true)
        XCTAssertNil(store.completedWorkDuration(for: id))
        XCTAssertNil(store.completedWorkDuration(for: "missing"))
    }

    func testStats() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let history: [String: [ActivitySpan]] = [
            "a": [ActivitySpan(kind: .working, start: t(0), end: t(30)),
                  ActivitySpan(kind: .waiting, start: t(30), end: t(34)),
                  ActivitySpan(kind: .working, start: t(34))],
            "b": [ActivitySpan(kind: .waiting, start: t(50), end: t(52))],
        ]
        let stats = ActivityStats.compute(history: history, now: t(60), window: 3600, bucketCount: 4, calendar: calendar)
        XCTAssertEqual(stats.buckets.count, 4)
        XCTAssertEqual(stats.buckets.map(\.working).reduce(0, +), 56, accuracy: 0.01)
        XCTAssertEqual(stats.buckets.map(\.waiting).reduce(0, +), 6, accuracy: 0.01)
        XCTAssertEqual(stats.averageReply ?? 0, 180, accuracy: 0.01)
        XCTAssertEqual(stats.sessionsToday, 2)
    }

    func testStatsSplitWorkByWhoMakesTheTool() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        // Keys as SessionStore writes them: the tool's raw value, then the session.
        let history: [String: [ActivitySpan]] = [
            "claude-code:a": [ActivitySpan(kind: .working, start: t(0), end: t(10))],
            "claude-code:project:chan_example1:cmsg_example1": [ActivitySpan(kind: .working, start: t(15), end: t(20))],
            "claude-web:b": [ActivitySpan(kind: .working, start: t(20), end: t(24))],
            "codex:c": [ActivitySpan(kind: .working, start: t(30), end: t(37))],
            "chatgpt-web:d": [ActivitySpan(kind: .working, start: t(40), end: t(43))],
        ]
        let stats = ActivityStats.compute(history: history, now: t(60), window: 3600, bucketCount: 4, calendar: calendar)
        // Claude Code and claude.ai are Claude's; Codex and ChatGPT are OpenAI's.
        XCTAssertEqual(stats.toolBuckets.map(\.claude).reduce(0, +), 19, accuracy: 0.01)
        XCTAssertEqual(stats.toolBuckets.map(\.codex).reduce(0, +), 10, accuracy: 0.01)
        XCTAssertEqual(stats.toolBuckets[1].claude, 9, accuracy: 0.01)
        XCTAssertEqual(stats.toolBuckets[2].claude, 0, accuracy: 0.01)
        XCTAssertEqual(stats.toolBuckets[2].codex, 10, accuracy: 0.01)
    }

    func testStatsThatDifferOnlyInTheToolSplitAreNotEqual() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let span = ActivitySpan(kind: .working, start: t(10), end: t(20))
        func stats(_ key: String) -> ActivityStats {
            ActivityStats.compute(history: [key: [span]], now: t(60), window: 3600, bucketCount: 4, calendar: calendar)
        }
        XCTAssertEqual(stats("claude-code:a").buckets.map(\.working), stats("codex:a").buckets.map(\.working))
        XCTAssertNotEqual(stats("claude-code:a"), stats("codex:a"))
        XCTAssertEqual(stats("claude-code:a"), stats("claude-code:a"))
    }
}

final class RemoveTests: XCTestCase {
    private func ev(_ kind: EventKind, _ s: Double, drivenBy: String? = nil) -> AgentEvent {
        AgentEvent(tool: .codex, kind: kind, sessionId: "x", at: Date(timeIntervalSince1970: s),
                   transcriptPath: "/x/rollout.jsonl", drivenBy: drivenBy)
    }

    func testRemovedSessionStaysOutUntilUserPromptsIt() {
        var store = SessionStore()
        store.apply(ev(.promptStart, 0))
        store.dismiss(id: "codex:x", at: Date(timeIntervalSince1970: 5))
        store.apply(ev(.toolActivity, 6))
        store.apply(ev(.turnEnd, 7))
        store.apply(ev(.promptStart, 8, drivenBy: "coordinator"))
        XCTAssertTrue(store.sessions.isEmpty)
        store.apply(ev(.promptStart, 9))
        XCTAssertEqual(store.sessions.count, 1)
    }

    func testRemovedSessionReturnsWhenItNeedsApproval() {
        var store = SessionStore()
        store.apply(ev(.promptStart, 0))
        store.dismiss(id: "codex:x")
        store.apply(ev(.needsApproval, 6))
        XCTAssertEqual(store.sessions["codex:x"]?.state, .needsApproval)
    }

    func testIgnoredThreadsNeverShow() {
        var store = SessionStore()
        store.apply(ev(.promptStart, 0))
        store.ignore(id: "codex:x")
        store.apply(ev(.promptStart, 9))
        XCTAssertTrue(store.sessions.isEmpty)
        XCTAssertNil(store.history?["codex:x"])
    }
}

#if canImport(SQLite3)
import SQLite3

final class CodexThreadIndexTests: XCTestCase {
    func testReadsNameAndSource() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        let sql = """
        CREATE TABLE threads (id TEXT PRIMARY KEY, name TEXT, title TEXT, thread_source TEXT, archived INTEGER);
        INSERT INTO threads VALUES ('u1', 'Fix login', 'a long first prompt', 'user', 0);
        INSERT INTO threads VALUES ('g1', NULL, 'This is an app-generated request', 'guardian_review', 0);
        INSERT INTO threads VALUES ('old', '', 't', NULL, 1);
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        defer { try? FileManager.default.removeItem(at: url) }

        let user = try XCTUnwrap(CodexThreadIndex.thread(id: "u1", database: url))
        XCTAssertEqual(user.name, "Fix login")
        XCTAssertFalse(user.isInternal)
        XCTAssertTrue(try XCTUnwrap(CodexThreadIndex.thread(id: "g1", database: url)).isInternal)
        let old = try XCTUnwrap(CodexThreadIndex.thread(id: "old", database: url))
        XCTAssertNil(old.name)
        XCTAssertTrue(old.archived)
        XCTAssertFalse(old.isInternal)
        XCTAssertNil(CodexThreadIndex.thread(id: "missing", database: url))
    }
}
#endif

final class TurnOutcomeTests: XCTestCase {
    private func judge(_ text: String, plan: RunProgress? = nil) -> TurnOutcome {
        TurnClassifier.classify(message: text, progress: plan).0
    }

    func testQuestionsNeedInput() {
        XCTAssertEqual(judge("I found two ways to fix this.\n\nWhich one do you prefer: A or B?"), .needsInput)
        XCTAssertEqual(judge("两个方案都可以。\n\n你想用哪一个？"), .needsInput)
        XCTAssertEqual(judge("Should I delete the old migration files first?"), .needsInput)
    }

    func testBlockedNeedsInput() {
        XCTAssertEqual(judge("I couldn't push: permission denied for the remote."), .needsInput)
        XCTAssertEqual(judge("构建失败了，需要你在 Xcode 里登录开发者账号。"), .needsInput)
    }

    func testFinishedWorkIsDoneEvenWithAnOffer() {
        XCTAssertEqual(judge("Pushed the fix and all tests pass.\n\nWant me to also update the README?"), .done)
        XCTAssertEqual(judge("已推送到 main，CI 通过。\n\n要不要我顺便更新 README？"), .done)
        XCTAssertEqual(judge("Done. The build succeeded."), .done)
    }

    func testOfferWithoutFinishedWorkStillNeedsInput() {
        XCTAssertEqual(judge("I've read the code.\n\nWant me to go ahead and refactor it?"), .needsInput)
    }

    func testNegatedCompletionIsNotDone() {
        XCTAssertEqual(judge("The migration is not finished yet; I'll pick it up next."), .replied)
        XCTAssertEqual(judge("还没完成，接下来会继续。"), .replied)
    }

    func testACompletionWordWithANegationIsNotDone() {
        XCTAssertEqual(judge("The crash is not fixed; the stack trace points at the cache."), .replied)
        XCTAssertEqual(judge("I haven't pushed the branch."), .replied)
        XCTAssertEqual(judge("The change isn’t merged."), .replied)
        XCTAssertEqual(judge("It has not yet been fully deployed."), .replied)
        XCTAssertEqual(judge("Two of the five steps are unfinished."), .replied)
        XCTAssertEqual(judge("测试没通过，我接着看日志。"), .replied)
        XCTAssertEqual(judge("CI 未通过。"), .replied)
    }

    func testAQuestionMarkInCodeOrALinkIsNotAQuestion() {
        XCTAssertEqual(judge("Fixed the crash: it now reads `user?.name` instead of force-unwrapping. All tests pass."), .done)
        XCTAssertEqual(judge("Done. The open ones are at https://github.com/example/app/pulls?state=open."), .done)
        // A real question around code or a link still asks.
        XCTAssertEqual(judge("Fixed it. Should `user?.name` fall back to an empty string?"), .needsInput)
        XCTAssertEqual(judge("Pushed. Can you open https://example.com/preview?"), .needsInput)
    }

    func testANegationElsewhereLeavesFinishedWorkDone() {
        XCTAssertEqual(judge("Fixed the crash and pushed. Nothing else was touched."), .done)
        XCTAssertEqual(judge("Not only fixed, it is also faster now."), .done)
        XCTAssertEqual(judge("The fix is merged; the old flag is no longer used."), .done)
        XCTAssertEqual(judge("已合并，没有其他改动。"), .done)
        XCTAssertEqual(judge("修好了，不影响其他功能。"), .done)
    }

    func testUnclearIsReplied() {
        XCTAssertEqual(judge("Here is a summary of the module structure and how the pieces fit."), .replied)
        XCTAssertEqual(judge(""), .replied)
    }

    func testFinishedPlanIsDone() {
        let (outcome, source) = TurnClassifier.classify(message: "Summary of changes.",
                                                        progress: RunProgress(done: 3, total: 3, current: nil))
        XCTAssertEqual(outcome, .done)
        XCTAssertEqual(source, .plan)
    }

    func testLastQuestion() {
        XCTAssertEqual(TurnClassifier.lastQuestion(in: "Fixed it. Should I push? Thanks."), "Should I push?")
        XCTAssertEqual(TurnClassifier.lastQuestion(in: "Tests pass on 1.2.0.\nShould I update README.md?"),
                       "Should I update README.md?")
        XCTAssertNil(TurnClassifier.lastQuestion(in: "Renamed it to notes.md."))
    }

    private func ev(_ kind: EventKind, _ s: Double, message: String? = nil, question: String? = nil,
                    scheduled: Int = 0) -> AgentEvent {
        var event = AgentEvent(tool: .claudeCode, kind: kind, sessionId: "q", at: Date(timeIntervalSince1970: s),
                               lastMessage: message)
        event.question = question
        event.scheduled = scheduled
        return event
    }

    func testStoreOutcomesAndCounts() {
        var store = SessionStore()
        store.apply(ev(.promptStart, 0))
        store.apply(ev(.turnEnd, 5, message: "Done. All tests pass."))
        XCTAssertEqual(store.sessions["claude-code:q"]?.isDone, true)
        XCTAssertEqual(store.needsUserCount, 0)
        XCTAssertEqual(store.doneCount, 1)

        store.apply(ev(.promptStart, 6))
        store.apply(ev(.question, 7, question: "Which database?"))
        var session = store.sessions["claude-code:q"]!
        XCTAssertEqual(session.outcome, .needsInput)
        XCTAssertEqual(session.outcomeSource, .asked)
        XCTAssertEqual(session.approvalDetail, "Which database?")
        XCTAssertEqual(store.needsUserCount, 1)
        store.apply(ev(.toolActivity, 9))
        XCTAssertEqual(store.sessions["claude-code:q"]?.state, .working)

        store.apply(ev(.turnEnd, 12, message: "Here is what I looked at."))
        session = store.sessions["claude-code:q"]!
        XCTAssertEqual(session.outcome, .replied)
        store.setOutcome(id: session.id, .done, source: .model, forMessage: "Here is what I looked at.")
        XCTAssertEqual(store.sessions["claude-code:q"]?.outcomeSource, .model)
        XCTAssertEqual(store.needsUserCount, 0)
    }

    func testAModelVerdictOfDoneEndsTheWaitOnTheLifeline() throws {
        var store = SessionStore()
        let start = Date().addingTimeInterval(-600)
        let message = "Here is what I looked at."
        store.apply(AgentEvent(tool: .claudeCode, kind: .promptStart, sessionId: "m", at: start, prompt: "Look into it"))
        store.apply(AgentEvent(tool: .claudeCode, kind: .turnEnd, sessionId: "m", at: start.addingTimeInterval(60),
                               lastMessage: message))
        let id = "claude-code:m"
        XCTAssertEqual(store.sessions[id]?.outcome, .replied)
        XCTAssertEqual(store.lifeline(for: id, now: Date()).last?.kind, .waiting)

        // The on-device model decides the reply was a finished turn.
        store.setOutcome(id: id, .done, source: .model, forMessage: message)
        XCTAssertEqual(store.sessions[id]?.isDone, true)
        let last = try XCTUnwrap(store.lifeline(for: id, now: Date()).last)
        XCTAssertEqual(last.kind, .background, "nobody waits on a finished session")
        XCTAssertEqual(last.idle, true, "and it is not work either")
        XCTAssertNotNil(store.lifeline(for: id, now: Date()).first { $0.kind == .waiting }?.end, "the wait has ended")
    }

    func testScheduledWakeUpKeepsItWorking() {
        var store = SessionStore()
        store.apply(ev(.promptStart, 0))
        store.apply(ev(.turnEnd, 5, message: "I'll check CI again in 10 minutes.", scheduled: 1))
        let session = store.sessions["claude-code:q"]!
        XCTAssertEqual(session.state, .working)
        XCTAssertTrue(session.isInBackground)
        XCTAssertEqual(store.needsUserCount, 0)
    }

    func testParserReadsQuestionAndCrons() {
        let pre: [String: Any] = ["session_id": "q", "hook_event_name": "PreToolUse", "tool_name": "AskUserQuestion",
                                  "tool_input": ["questions": [["question": "Which one?"]]]]
        let question = EventParser.parse(tool: .claudeCode, payload: pre, at: Date(), terminal: TerminalContext())
        XCTAssertEqual(question?.kind, .question)
        XCTAssertEqual(question?.question, "Which one?")
        let other: [String: Any] = ["session_id": "q", "hook_event_name": "PreToolUse", "tool_name": "Bash"]
        XCTAssertNil(EventParser.parse(tool: .claudeCode, payload: other, at: Date(), terminal: TerminalContext()))
        let stop: [String: Any] = ["session_id": "q", "hook_event_name": "Stop", "session_crons": [["id": "c"]]]
        XCTAssertEqual(EventParser.parse(tool: .claudeCode, payload: stop, at: Date(), terminal: TerminalContext())?.scheduled, 1)
    }
}

final class TidyTests: XCTestCase {
    func testCodexHelperThreadsAreIgnored() {
        var store = SessionStore()
        var helper = AgentEvent(tool: .codex, kind: .promptStart, sessionId: "h", at: Date(),
                                prompt: "This is an app-generated request for a suggested next user message.")
        helper.transcriptPath = nil
        store.apply(helper)
        var unsaved = AgentEvent(tool: .codex, kind: .promptStart, sessionId: "u", at: Date(), prompt: "anything")
        unsaved.transcriptPath = ""
        store.apply(unsaved)
        let real = AgentEvent(tool: .codex, kind: .promptStart, sessionId: "r", at: Date(), prompt: "fix it",
                              transcriptPath: "/x/rollout.jsonl")
        store.apply(real)
        XCTAssertEqual(Array(store.sessions.keys), ["codex:r"])
    }

    func testTidyJudgesOldTurnsAndRestoreUndoesRemove() throws {
        var store = SessionStore()
        store.apply(AgentEvent(tool: .claudeCode, kind: .promptStart, sessionId: "a", at: Date(), transcriptPath: "/t"))
        store.apply(AgentEvent(tool: .claudeCode, kind: .turnEnd, sessionId: "a", at: Date(), lastMessage: "Pushed. All tests pass."))
        var data = try JSONEncoder().encode(store)
        // Simulate a file written before outcomes existed.
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var sessions = try XCTUnwrap(json["sessions"] as? [String: [String: Any]])
        sessions["claude-code:a"]?["outcome"] = nil
        sessions["claude-code:a"]?["outcomeSource"] = nil
        json["sessions"] = sessions
        data = try JSONSerialization.data(withJSONObject: json)
        var old = try JSONDecoder().decode(SessionStore.self, from: data)
        XCTAssertNil(old.sessions["claude-code:a"]?.outcome)
        old.tidy()
        XCTAssertEqual(old.sessions["claude-code:a"]?.outcome, .done)

        let session = try XCTUnwrap(old.sessions["claude-code:a"])
        old.dismiss(id: session.id)
        XCTAssertTrue(old.sessions.isEmpty)
        old.restore(session)
        XCTAssertEqual(old.sessions.count, 1)
        XCTAssertFalse(old.dismissed?.contains(session.id) ?? false)
    }
}

final class AlertPlannerTests: XCTestCase {
    private func ev(_ kind: EventKind, _ s: Double, id: String = "n", message: String? = nil) -> AgentEvent {
        AgentEvent(tool: .claudeCode, kind: kind, sessionId: id, at: Date(timeIntervalSince1970: s), lastMessage: message)
    }

    func testAnnouncesEachMomentOnceAndOnlyEnabledKinds() {
        var store = SessionStore()
        var planner = AlertPlanner()
        planner.prime(Array(store.sessions.values))
        let enabled: Set<AlertKind> = [.approval, .input]

        store.apply(ev(.promptStart, 0))
        store.apply(ev(.needsApproval, 5))
        var result = planner.changes(in: Array(store.sessions.values), enabled: enabled)
        XCTAssertEqual(result.post.map(\.id), ["claude-code:n"])
        result = planner.changes(in: Array(store.sessions.values), enabled: enabled)
        XCTAssertTrue(result.post.isEmpty, "the same moment is announced once")

        store.apply(ev(.toolActivity, 8))
        result = planner.changes(in: Array(store.sessions.values), enabled: enabled)
        XCTAssertEqual(result.ended, ["claude-code:n"], "answered approval is withdrawn")

        store.apply(ev(.turnEnd, 12, message: "Done. All tests pass."))
        result = planner.changes(in: Array(store.sessions.values), enabled: enabled)
        XCTAssertTrue(result.post.isEmpty, "DONE is off here")
        result = planner.changes(in: Array(store.sessions.values), enabled: [.done])
        XCTAssertTrue(result.post.isEmpty, "already seen")
    }

    func testANewMomentReplacesTheOldNotificationAtOnce() {
        var store = SessionStore()
        var planner = AlertPlanner()
        planner.prime([])
        let id = "claude-code:n"

        store.apply(ev(.promptStart, 0))
        store.apply(ev(.needsApproval, 5))
        XCTAssertEqual(planner.changes(in: Array(store.sessions.values), enabled: [.approval, .input]).post.map(\.id), [id])

        // The approval is turned down and the turn ends with a question.
        store.apply(ev(.turnEnd, 9, message: "I couldn't run it. Which branch should I use?"))
        var result = planner.changes(in: Array(store.sessions.values), enabled: [.approval, .input])
        XCTAssertEqual(result.ended, [id], "the APPROVE banner is withdrawn")
        XCTAssertEqual(result.post.map(\.id), [id], "and NEEDS INPUT is announced in the same pass")

        // A new moment of a kind that is turned off still withdraws the old one.
        store.apply(ev(.promptStart, 20))
        store.apply(ev(.needsApproval, 25))
        _ = planner.changes(in: Array(store.sessions.values), enabled: [.approval])
        store.apply(ev(.turnEnd, 30, message: "Done. All tests pass."))
        result = planner.changes(in: Array(store.sessions.values), enabled: [.approval])
        XCTAssertEqual(result.ended, [id])
        XCTAssertTrue(result.post.isEmpty, "DONE is off")

        // A session that leaves the list withdraws its notification.
        store.apply(ev(.needsApproval, 40))
        _ = planner.changes(in: Array(store.sessions.values), enabled: [.approval])
        result = planner.changes(in: [], enabled: [.approval])
        XCTAssertEqual(result.ended, [id])
        XCTAssertTrue(result.post.isEmpty)
    }

    func testPrimeDoesNotReplayOldNews() {
        var store = SessionStore()
        store.apply(ev(.promptStart, 0))
        store.apply(ev(.needsApproval, 5))
        var planner = AlertPlanner()
        planner.prime(Array(store.sessions.values))
        XCTAssertTrue(planner.changes(in: Array(store.sessions.values), enabled: Set(AlertKind.allCases)).post.isEmpty)
    }
}

final class StalledAlertTests: XCTestCase {
    private func ev(_ kind: EventKind, _ minutes: Double, id: String = "s", background: Int = 0) -> AgentEvent {
        AgentEvent(tool: .claudeCode, kind: kind, sessionId: id, at: Date(timeIntervalSince1970: minutes * 60),
                   prompt: kind == .promptStart ? "Long build" : nil, backgroundTasks: background)
    }
    private func at(_ minutes: Double) -> Date { Date(timeIntervalSince1970: minutes * 60) }

    func testStallIsAnnouncedOnceAndWithdrawnAfterANewEvent() throws {
        var store = SessionStore()
        var planner = AlertPlanner()
        let enabled = Set(AlertKind.allCases)
        store.apply(ev(.promptStart, 0))
        planner.prime(Array(store.sessions.values), now: at(1))

        var result = planner.changes(in: Array(store.sessions.values), enabled: enabled, now: at(20))
        XCTAssertTrue(result.post.isEmpty && result.ended.isEmpty, "not quiet yet")

        result = planner.changes(in: Array(store.sessions.values), enabled: enabled, now: at(31))
        XCTAssertEqual(result.post.map(\.id), ["claude-code:s"])
        XCTAssertEqual(try XCTUnwrap(result.post.first).alertKind(now: at(31)), .stalled)

        result = planner.changes(in: Array(store.sessions.values), enabled: enabled, now: at(32))
        XCTAssertTrue(result.post.isEmpty, "the same stall is announced once")
        result = planner.changes(in: Array(store.sessions.values), enabled: enabled, now: at(90))
        XCTAssertTrue(result.post.isEmpty && result.ended.isEmpty, "still the same stall")

        store.apply(ev(.toolActivity, 91))
        result = planner.changes(in: Array(store.sessions.values), enabled: enabled, now: at(91))
        XCTAssertTrue(result.post.isEmpty)
        XCTAssertEqual(result.ended, ["claude-code:s"], "a new event ends the stall")

        result = planner.changes(in: Array(store.sessions.values), enabled: enabled, now: at(122))
        XCTAssertEqual(result.post.map(\.id), ["claude-code:s"], "a later stall is a new moment")
    }

    func testStallNotAnnouncedWhenDisabled() {
        var store = SessionStore()
        var planner = AlertPlanner()
        store.apply(ev(.promptStart, 0))
        planner.prime(Array(store.sessions.values), now: at(1))
        let enabled: Set<AlertKind> = [.approval, .input, .replied, .done]
        XCTAssertTrue(planner.changes(in: Array(store.sessions.values), enabled: enabled, now: at(31)).post.isEmpty)
        // Turning it on later doesn't replay a stall that was already seen.
        XCTAssertTrue(planner.changes(in: Array(store.sessions.values), enabled: Set(AlertKind.allCases), now: at(32)).post.isEmpty)
    }

    func testBackgroundAndRecentRunsAreNotStalled() throws {
        var store = SessionStore()
        store.apply(ev(.promptStart, 0, id: "bg"))
        store.apply(ev(.turnEnd, 1, id: "bg", background: 1))
        let background = try XCTUnwrap(store.sessions["claude-code:bg"])
        XCTAssertTrue(background.isInBackground)
        XCTAssertNil(background.alertKind(now: at(120)))

        store.apply(ev(.promptStart, 0, id: "live"))
        XCTAssertNil(try XCTUnwrap(store.sessions["claude-code:live"]).alertKind(now: at(29)))
    }

    func testPrimeDoesNotReplayAnOldStall() {
        var store = SessionStore()
        store.apply(ev(.promptStart, 0))
        var planner = AlertPlanner()
        planner.prime(Array(store.sessions.values), now: at(45))
        XCTAssertTrue(planner.changes(in: Array(store.sessions.values), enabled: Set(AlertKind.allCases), now: at(46)).post.isEmpty)
    }
}

final class OverlapTests: XCTestCase {
    private func store(_ runs: [(id: String, cwd: String?, working: Bool)], tool: AgentTool = .claudeCode) -> [Session] {
        var store = SessionStore()
        for run in runs {
            store.apply(AgentEvent(tool: tool, kind: .promptStart, sessionId: run.id, at: Date(), prompt: "Task \(run.id)",
                                   cwd: run.cwd, transcriptPath: "/t/\(run.id)"))
            if !run.working {
                store.apply(AgentEvent(tool: tool, kind: .turnEnd, sessionId: run.id, at: Date(), lastMessage: "Done."))
            }
        }
        return store.ordered()
    }

    func testSameFolderAndNestedFoldersOverlap() {
        let sessions = store([("a", "/Users/me/app", true), ("b", "/Users/me/app/", true),
                              ("c", "/Users/me/app/Sources", true), ("d", "/Users/me/apple", true)])
        let overlap = Overlap.sameRepo(sessions)
        XCTAssertEqual(Set(overlap["claude-code:a"]?.map(\.sessionId) ?? []), ["b", "c"])
        XCTAssertEqual(Set(overlap["claude-code:b"]?.map(\.sessionId) ?? []), ["a", "c"])
        XCTAssertEqual(Set(overlap["claude-code:c"]?.map(\.sessionId) ?? []), ["a", "b"])
        XCTAssertNil(overlap["claude-code:d"], "/Users/me/apple is not inside /Users/me/app")
    }

    func testSiblingsDoNotOverlap() {
        let overlap = Overlap.sameRepo(store([("a", "/w/x/one", true), ("b", "/w/x/two", true)]))
        XCTAssertTrue(overlap.isEmpty)
    }

    func testOnlyWorkingSessionsWithAFolderCount() {
        let sessions = store([("a", "/repo", true), ("b", "/repo", false), ("c", nil, true), ("d", nil, true)])
        XCTAssertTrue(Overlap.sameRepo(sessions).isEmpty, "finished runs and folderless chats never overlap")

        let three = store([("a", "/repo", true), ("b", "/repo/../repo/", true), ("c", "/repo", false)])
        let overlap = Overlap.sameRepo(three)
        XCTAssertEqual(overlap["claude-code:a"]?.map(\.sessionId), ["b"])
        XCTAssertNil(overlap["claude-code:c"])
    }

    func testContainsIsByPathComponent() {
        XCTAssertTrue(Overlap.contains("/a", "/a/b"))
        XCTAssertTrue(Overlap.contains("/a", "/a"))
        XCTAssertFalse(Overlap.contains("/a", "/ab"))
        XCTAssertFalse(Overlap.contains("/a/b", "/a"))
        XCTAssertTrue(Overlap.contains("/", "/a"))
    }
}

final class WebBridgeTests: XCTestCase {
    func testFramingRoundTrip() throws {
        let framed = WebBridge.frame(["ok": true])
        var cursor = 0
        let body = try XCTUnwrap(WebBridge.readMessage { count in
            defer { cursor += count }
            return framed.subdata(in: cursor..<min(cursor + count, framed.count))
        })
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Bool])
        XCTAssertEqual(object["ok"], true)
        XCTAssertNil(WebBridge.readMessage { _ in Data([1, 0]) })
    }

    func testMessagesBecomeEvents() throws {
        let start = try XCTUnwrap(WebBridge.record(from: [
            "site": "chatgpt", "event": "start", "conversation": "abc", "url": "https://chatgpt.com/c/abc",
            "title": "Fix login", "prompt": "why does login fail",
        ]))
        XCTAssertEqual(start.tool, .chatgpt)
        XCTAssertEqual(start.payload["hook_event_name"] as? String, "UserPromptSubmit")
        XCTAssertNil(WebBridge.record(from: ["site": "chatgpt", "event": "ping"]))
        XCTAssertNil(WebBridge.record(from: ["site": "other", "event": "start", "conversation": "x"]))

        var store = SessionStore()
        let parse = { (record: (tool: AgentTool, payload: [String: Any])) in
            EventParser.parse(tool: record.tool, payload: record.payload, at: Date(), terminal: TerminalContext(bundleId: "com.google.Chrome"))!
        }
        store.apply(parse(start))
        var session = try XCTUnwrap(store.sessions["chatgpt-web:abc"])
        XCTAssertEqual(session.title, "Fix login")
        XCTAssertEqual(session.webURL, "https://chatgpt.com/c/abc")
        XCTAssertEqual(session.activity, "Writing a reply")
        XCTAssertEqual(session.terminal.appName, "Chrome")

        store.apply(parse(try XCTUnwrap(WebBridge.record(from: [
            "site": "chatgpt", "event": "stop", "conversation": "abc", "reply": "Here is the fix. All tests pass now.",
        ]))))
        session = try XCTUnwrap(store.sessions["chatgpt-web:abc"])
        XCTAssertEqual(session.state, .yourTurn)
        XCTAssertEqual(session.outcome, .done)

        store.apply(parse(try XCTUnwrap(WebBridge.record(from: [
            "site": "chatgpt", "event": "title", "conversation": "abc", "title": "Login bug",
        ]))))
        XCTAssertEqual(store.sessions["chatgpt-web:abc"]?.title, "Login bug")
        store.apply(parse(try XCTUnwrap(WebBridge.record(from: [
            "site": "claude", "event": "title", "conversation": "zzz", "title": "Just opened",
        ]))))
        XCTAssertNil(store.sessions["claude-web:zzz"], "opening a page doesn't make a session")
    }

    func testATitleUpdateRenamesOnlyAndKeepsTheUsersName() throws {
        var store = SessionStore()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let parse = { (message: [String: Any], at: Date) throws -> AgentEvent in
            let record = try XCTUnwrap(WebBridge.record(from: message))
            return try XCTUnwrap(EventParser.parse(tool: record.tool, payload: record.payload, at: at,
                                                   terminal: TerminalContext()))
        }
        store.apply(try parse(["site": "claude", "event": "start", "conversation": "c1",
                               "url": "https://claude.ai/chat/c1", "prompt": "plan the trip"], t0))
        let key = "claude-web:c1"
        let started = try XCTUnwrap(store.sessions[key])

        let long = String(repeating: "Plan ", count: 20)
        store.apply(try parse(["site": "claude", "event": "title", "conversation": "c1", "title": long,
                               "url": "https://claude.ai/chat/c1?x=1"], t0.addingTimeInterval(60)))
        var session = try XCTUnwrap(store.sessions[key])
        XCTAssertEqual(session.title, TextUtils.truncate(long, limit: 60))
        XCTAssertEqual(session.titleSettled, true)
        XCTAssertEqual(session.webURL, "https://claude.ai/chat/c1?x=1")
        XCTAssertEqual(session.state, started.state, "a new title is not activity")
        XCTAssertEqual(session.lastEventAt, started.lastEventAt)

        store.rename(id: key, to: "Mine")
        store.apply(try parse(["site": "claude", "event": "title", "conversation": "c1", "title": "Trip plan"],
                              t0.addingTimeInterval(120)))
        session = try XCTUnwrap(store.sessions[key])
        XCTAssertEqual(session.title, "Mine", "the page title never replaces the user's name")
        XCTAssertEqual(session.webURL, "https://claude.ai/chat/c1?x=1", "no URL in the update keeps the old one")
    }

    func testConnectorWritesManifestsOnlyForInstalledBrowsers() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let chrome = home.appendingPathComponent("Library/Application Support/Google/Chrome")
        try FileManager.default.createDirectory(at: chrome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let connector = BrowserConnector(home: home)
        let helper = URL(fileURLWithPath: "/Users/me/.airuns/bin/airuns-hook")
        XCTAssertEqual(connector.status(helper: helper).map(\.connected), [false])
        XCTAssertEqual(try connector.install(helper: helper), ["Chrome"])
        XCTAssertEqual(connector.status(helper: helper).map(\.connected), [true])
        let file = chrome.appendingPathComponent("NativeMessagingHosts/\(WebBridge.hostName).json")
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        XCTAssertEqual(manifest["allowed_origins"] as? [String], [WebBridge.allowedOrigin])
        XCTAssertEqual(manifest["type"] as? String, "stdio")
        connector.uninstall()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
}
