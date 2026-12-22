//
//  AgentStatusSnapshot.swift
//  Ghostwire
//
//  HW-2: what a local reader is told about agent sessions.
//
//  Deliberately NOT `SessionState` made Codable. These types are an allowlist:
//  a field added to `SessionState` later stays private until someone adds it
//  here on purpose. Never add cwd, pid, tty, transcriptPath or chat items.
//

import Foundation

struct AgentStatusSnapshot: Codable, Equatable, Sendable {
    static let version = 1

    let v: Int
    /// New each time the server starts, so a reader can tell a restart from a
    /// `seq` that went backwards.
    let instance: String
    let seq: Int
    let sentAt: Date
    let sessions: [AgentStatusSession]
}

struct AgentStatusSession: Codable, Equatable, Sendable {
    enum State: String, Codable, Sendable {
        case idle
        case working
        case waitingForInput = "waiting_for_input"
        case needsApproval = "needs_approval"
        case compacting
    }

    let id: String
    let agent: String?
    let project: String
    let title: String?
    let state: State
    let needsAttention: Bool
    let lastActivity: Date
    let request: AgentStatusRequest?

    /// Written out so absent values are an explicit `null`, not a missing key
    /// (which is what the synthesized encoder produces).
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(agent, forKey: .agent)
        try container.encode(project, forKey: .project)
        try container.encode(title, forKey: .title)
        try container.encode(state, forKey: .state)
        try container.encode(needsAttention, forKey: .needsAttention)
        try container.encode(lastActivity, forKey: .lastActivity)
        try container.encode(request, forKey: .request)
    }
}

struct AgentStatusRequest: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case approval, choice, plan
    }

    enum AnswerIn: String, Codable, Sendable {
        case ghostwire, terminal
    }

    /// The exact `toolUseId`.
    let id: String
    let kind: Kind
    let tool: String
    let receivedAt: Date
    /// Other gates waiting behind this one.
    let queued: Int
    let answerIn: AnswerIn
    /// A clipped hint. NEVER the text someone approves (GW-139).
    let summary: String?

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(kind, forKey: .kind)
        try container.encode(tool, forKey: .tool)
        try container.encode(receivedAt, forKey: .receivedAt)
        try container.encode(queued, forKey: .queued)
        try container.encode(answerIn, forKey: .answerIn)
        try container.encode(summary, forKey: .summary)
    }
}

// MARK: - Mapping

extension AgentStatusSession {
    static let maxTextLength = 200

    /// `[SessionState]` → what gets sent: ended sessions dropped, attention
    /// first, then most recent, then id so ties never reorder.
    static func list(from sessions: [SessionState], includeDetails: Bool) -> [AgentStatusSession] {
        sessions
            .sorted { lhs, rhs in
                if lhs.needsAttention != rhs.needsAttention { return lhs.needsAttention }
                if lhs.lastActivity != rhs.lastActivity { return lhs.lastActivity > rhs.lastActivity }
                return lhs.sessionId < rhs.sessionId
            }
            .compactMap { AgentStatusSession($0, includeDetails: includeDetails) }
    }

    private init?(_ session: SessionState, includeDetails: Bool) {
        switch session.phase {
        case .idle: state = .idle
        case .processing: state = .working
        case .waitingForInput: state = .waitingForInput
        case .waitingForApproval: state = .needsApproval
        case .compacting: state = .compacting
        case .ended: return nil
        }
        id = session.sessionId
        agent = session.agent
        project = session.projectName
        // Not `displayTitle`: with no title it falls back to the first prompt.
        title = includeDetails ? session.conversationInfo.summary.map(Self.clip) : nil
        needsAttention = session.needsAttention
        lastActivity = Self.wholeSeconds(session.lastActivity)
        request = session.activePermission.map { gate in
            AgentStatusRequest(
                id: gate.toolUseId,
                kind: Self.kind(tool: gate.toolName),
                tool: gate.toolName,
                receivedAt: Self.wholeSeconds(gate.receivedAt),
                queued: session.pendingPermissions.filter { $0.toolUseId != gate.toolUseId }.count,
                answerIn: gate.gateMode == .handedOff ? .terminal : .ghostwire,
                summary: includeDetails ? Self.command(gate.toolInput).map(Self.clip) : nil)
        }
    }

    private static func kind(tool: String) -> AgentStatusRequest.Kind {
        switch tool {
        case "AskUserQuestion": return .choice
        case "ExitPlanMode": return .plan
        default: return .approval
        }
    }

    /// A real command or nothing. Not `commandSummary`: for other tools it falls
    /// back to every argument, which for a Write includes the file's contents.
    private static func command(_ input: [String: AnyCodable]?) -> String? {
        let value = input?["command"]?.value ?? input?["cmd"]?.value
        return (value as? String)?.replacingOccurrences(of: "\n", with: " ")
    }

    /// Dates go out as whole seconds, so they are compared as whole seconds:
    /// otherwise two updates in one second would send identical JSON twice.
    private static func wholeSeconds(_ date: Date) -> Date {
        Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
    }

    private static func clip(_ text: String) -> String {
        text.count > maxTextLength ? String(text.prefix(maxTextLength)) + "…" : text
    }
}
