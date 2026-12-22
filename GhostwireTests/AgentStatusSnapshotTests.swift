//
//  AgentStatusSnapshotTests.swift
//  GhostwireTests
//
//  HW-2: SessionState → what a local reader is told. The privacy cases matter
//  most: everything not on the allowlist must stay on this side.
//

import XCTest

@testable import Ghostwire

final class AgentStatusSnapshotTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func gate(
        _ id: String = "tool-1", tool: String = "Bash", input: [String: AnyCodable]? = nil,
        mode: PermissionGateMode = .held
    ) -> PermissionContext {
        var gate = PermissionContext(
            toolUseId: id, toolName: tool, toolInput: input, receivedAt: base)
        gate.gateMode = mode
        return gate
    }

    private func session(
        _ id: String = "s", phase: SessionPhase = .idle, pending: [PermissionContext] = [],
        title: String? = nil, activity: TimeInterval = 0
    ) -> SessionState {
        SessionState(
            sessionId: id, cwd: "/Users/private-person/code/demo", pid: 987_654,
            tty: "ttys-private", agent: "claude", transcriptPath: "/private-transcript.jsonl",
            phase: phase, pendingPermissions: pending,
            conversationInfo: ConversationInfo(
                summary: title, lastMessage: "private-last-message", lastMessageRole: nil,
                lastToolName: nil, firstUserMessage: "private-first-message",
                lastUserMessageDate: nil),
            lastActivity: base.addingTimeInterval(activity))
    }

    private func map(_ sessions: SessionState..., details: Bool = false) -> [AgentStatusSession] {
        AgentStatusSession.list(from: sessions, includeDetails: details)
    }

    private func json(_ sessions: [AgentStatusSession]) throws -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .withoutEscapingSlashes
        return String(decoding: try encoder.encode(sessions), as: UTF8.self)
    }

    func testEveryPhase() {
        let expected: [(SessionPhase, AgentStatusSession.State, Bool)] = [
            (.idle, .idle, false),
            (.processing, .working, false),
            (.waitingForInput, .waitingForInput, true),
            (.waitingForApproval(gate()), .needsApproval, true),
            (.compacting, .compacting, false),
        ]
        for (phase, state, attention) in expected {
            let mapped = map(session(phase: phase))
            XCTAssertEqual(mapped.first?.state, state)
            XCTAssertEqual(mapped.first?.needsAttention, attention, "\(state)")
            XCTAssertEqual(mapped.first?.request != nil, state == .needsApproval, "\(state)")
        }
        XCTAssertTrue(map(session(phase: .ended)).isEmpty)
    }

    func testStateNamesOnTheWire() {
        XCTAssertEqual(
            [AgentStatusSession.State.idle, .working, .waitingForInput, .needsApproval, .compacting]
                .map(\.rawValue),
            ["idle", "working", "waiting_for_input", "needs_approval", "compacting"])
    }

    func testRequestKinds() {
        let expected: [(String, AgentStatusRequest.Kind)] = [
            ("AskUserQuestion", .choice), ("ExitPlanMode", .plan), ("Bash", .approval),
            ("mcp__linear__save_issue", .approval),
        ]
        for (tool, kind) in expected {
            let request = map(session(phase: .waitingForApproval(gate(tool: tool)))).first?.request
            XCTAssertEqual(request?.kind, kind, tool)
            XCTAssertEqual(request?.tool, tool)
        }
    }

    func testAnswerInIsTerminalOnlyAfterHandoff() {
        for (mode, answerIn) in [
            (PermissionGateMode.held, AgentStatusRequest.AnswerIn.ghostwire),
            (.terminalFirst, .ghostwire), (.handedOff, .terminal),
        ] {
            let request = map(session(phase: .waitingForApproval(gate(mode: mode)))).first?.request
            XCTAssertEqual(request?.answerIn, answerIn)
        }
    }

    func testRequestIdIsExactAndQueuedCountsOnlyTheOthers() {
        let active = gate("toolu_01ABC")
        let request = map(
            session(
                phase: .waitingForApproval(active),
                pending: [active, gate("toolu_2"), gate("toolu_3")])
        ).first?.request
        XCTAssertEqual(request?.id, "toolu_01ABC")
        XCTAssertEqual(request?.queued, 2)
        XCTAssertEqual(
            map(session(phase: .waitingForApproval(active), pending: [active]))
                .first?.request?.queued, 0)
    }

    func testSortsAttentionThenRecencyThenId() {
        let mapped = map(
            session("idle-new", activity: 100),
            session("b", activity: 50), session("a", activity: 50),
            session("input-old", phase: .waitingForInput, activity: 1),
            session("approval-new", phase: .waitingForApproval(gate()), activity: 2))
        XCTAssertEqual(mapped.map(\.id), ["approval-new", "input-old", "idle-new", "a", "b"])
    }

    func testDetailsOffSendsNoTitleOrCommand() throws {
        let command: [String: AnyCodable] = ["command": AnyCodable("private-command")]
        let text = try json(
            map(session(phase: .waitingForApproval(gate(input: command)), title: "private-title")))
        XCTAssertFalse(text.contains("private"), text)
        XCTAssertTrue(text.contains("\"title\":null"), text)
        XCTAssertTrue(text.contains("\"summary\":null"), text)
    }

    func testDetailsOnSendsClippedTitleAndCommandButNothingElsePrivate() throws {
        let long = String(repeating: "x", count: 201)
        let exact = String(repeating: "y", count: 200)
        let mapped = map(
            session(
                phase: .waitingForApproval(gate(input: ["command": AnyCodable(long)])),
                title: exact),
            details: true)
        XCTAssertEqual(mapped.first?.title, exact)
        XCTAssertEqual(mapped.first?.request?.summary, String(repeating: "x", count: 200) + "…")
        let text = try json(mapped)
        XCTAssertFalse(text.contains("private"), text)
        XCTAssertFalse(text.contains("987654"), text)
    }

    func testDetailsOnNeverFallsBackToThePromptOrToolArguments() throws {
        let write: [String: AnyCodable] = [
            "file_path": AnyCodable("/private-path"), "content": AnyCodable("private-content"),
        ]
        let mapped = map(
            session(phase: .waitingForApproval(gate(tool: "Write", input: write))), details: true)
        XCTAssertNil(mapped.first?.title)
        XCTAssertNil(mapped.first?.request?.summary)
        let text = try json(mapped)
        XCTAssertFalse(text.contains("private"), text)

        let codex = gate(tool: "exec_command", input: ["cmd": AnyCodable("ls\n-la")])
        XCTAssertEqual(
            map(session(phase: .waitingForApproval(codex)), details: true).first?.request?.summary,
            "ls -la")
    }

    /// The allowlist itself: a new key on the wire has to be a deliberate edit.
    func testExactKeys() throws {
        let data = Data(try json(map(session(phase: .waitingForApproval(gate())))).utf8)
        let object = try XCTUnwrap(
            (JSONSerialization.jsonObject(with: data) as? [[String: Any]])?.first)
        XCTAssertEqual(
            Set(object.keys),
            ["id", "agent", "project", "title", "state", "needsAttention", "lastActivity", "request"])
        XCTAssertEqual(object["project"] as? String, "demo")
        XCTAssertEqual(object["lastActivity"] as? String, "2027-01-15T08:00:00Z")
        let request = try XCTUnwrap(object["request"] as? [String: Any])
        XCTAssertEqual(
            Set(request.keys),
            ["id", "kind", "tool", "receivedAt", "queued", "answerIn", "summary"])
    }

    func testUpdatesWithinOneSecondAreTheSameContent() {
        XCTAssertEqual(map(session(activity: 0.1)), map(session(activity: 0.9)))
    }
}
