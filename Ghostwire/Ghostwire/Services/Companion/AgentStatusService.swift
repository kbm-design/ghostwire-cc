//
//  AgentStatusService.swift
//  Ghostwire
//
//  HW-2: owns the agent status server — follows the Settings switches and feeds
//  it from SessionStore. Off by default; while off there is no socket, no token
//  file and no subscription.
//

import Combine
import Defaults
import Foundation
import NIOCore

@MainActor
final class AgentStatusService: ObservableObject {
    enum Status: Equatable {
        case stopped
        case running(port: Int)
        case portInUse
        case failed(String)
    }

    static let shared = AgentStatusService(
        sessions: SessionStore.shared.sessionsPublisher,
        includeDetails: Defaults[.agentStatusIncludesDetails])

    /// Its own token, in its own folder. The gateway's store does the careful
    /// file work (0600 file, 0700 folder, atomic); the empty in-memory secret
    /// store is what stops its Keychain migration adopting the GATEWAY's token.
    nonisolated static func tokenStore(
        fileURL: URL = GatewayTokenStore.canonicalURL
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Companion", isDirectory: true)
            .appendingPathComponent("status-token")
    ) -> GatewayTokenStore {
        GatewayTokenStore(fileURL: fileURL, keychain: InMemoryMCPSecretStore())
    }

    /// Launch hook. Skipped under tests: the test host is the real app, and it
    /// must not take the port from the copy that is actually in use.
    static func startIfEnabled() {
        guard NSClassFromString("XCTestCase") == nil else { return }
        guard Defaults[.agentStatusSharingEnabled] else { return }
        shared.setEnabled(true)
    }

    @Published private(set) var status: Status = .stopped

    private let sessions: AnyPublisher<[SessionState], Never>
    private let includeDetails: CurrentValueSubject<Bool, Never>
    private let configuration: AgentStatusServer.Configuration
    private let tokenStore: GatewayTokenStore

    private var wanted = false
    private var transition: Task<Void, Never>?
    private var server: AgentStatusServer?
    private var subscription: AnyCancellable?

    init(
        sessions: AnyPublisher<[SessionState], Never>,
        includeDetails: Bool,
        configuration: AgentStatusServer.Configuration = .init(),
        tokenStore: GatewayTokenStore = AgentStatusService.tokenStore()
    ) {
        self.sessions = sessions
        self.includeDetails = CurrentValueSubject(includeDetails)
        self.configuration = configuration
        self.tokenStore = tokenStore
    }

    func setIncludeDetails(_ on: Bool) { includeDetails.send(on) }

    /// Transitions run one after another and each reads the latest wish, so
    /// flicking the switch quickly always settles where the switch ended up.
    @discardableResult
    func setEnabled(_ on: Bool) -> Task<Void, Never> {
        wanted = on
        let previous = transition
        let task = Task {
            await previous?.value
            await reconcile()
        }
        transition = task
        return task
    }

    private func reconcile() async {
        if wanted, server == nil {
            await start()
        } else if !wanted {
            subscription = nil
            await server?.stop()
            server = nil
            status = .stopped
        }
    }

    private func start() async {
        let token = tokenStore.loadOrCreate()
        // The store still returns a token when it can't read or save the file.
        // Readers only have the file, so running with that one would refuse them all.
        let saved = try? String(contentsOf: tokenStore.fileURL, encoding: .utf8)
        guard saved?.trimmingCharacters(in: .whitespacesAndNewlines) == token else {
            let path = tokenStore.fileURL.path
            status = .failed("can't read or save the token file at \(path)")
            AgentStatusServer.log.error(
                "agent status not started: no usable token file at \(path, privacy: .public)")
            return
        }
        let server = AgentStatusServer(configuration: configuration, token: token)
        // Subscribed before binding: the publisher replays its current value, so
        // the first reader never sees an empty list that isn't true.
        subscription = sessions.combineLatest(includeDetails)
            .sink { [weak server] sessions, includeDetails in
                server?.publish(
                    AgentStatusSession.list(from: sessions, includeDetails: includeDetails))
            }
        do {
            let port = try await server.start()
            self.server = server
            status = .running(port: port)
        } catch {
            subscription = nil
            await server.stop()
            status = (error as? IOError)?.errnoCode == EADDRINUSE
                ? .portInUse : .failed(error.localizedDescription)
            AgentStatusServer.log.error(
                "agent status could not listen on port \(self.configuration.port, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }
}
