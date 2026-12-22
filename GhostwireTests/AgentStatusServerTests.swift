//
//  AgentStatusServerTests.swift
//  GhostwireTests
//
//  HW-2: the local status server over real sockets. Port 0 everywhere — the
//  copy of Ghostwire in use may be holding 51763.
//

import Combine
import NIOCore
import XCTest

@testable import Ghostwire

final class AgentStatusServerTests: XCTestCase {
    private var servers: [AgentStatusServer] = []

    override func tearDown() async throws {
        for server in servers { await server.stop() }
        servers = []
    }

    // MARK: - Helpers

    private func makeServer(
        _ sessions: [AgentStatusSession] = [],
        configure: (inout AgentStatusServer.Configuration) -> Void = { _ in }
    ) async throws -> (AgentStatusServer, Int) {
        var configuration = AgentStatusServer.Configuration()
        configuration.port = 0
        configuration.groupingDelay = .milliseconds(30)
        configure(&configuration)
        let server = AgentStatusServer(
            configuration: configuration, token: "secret", sessions: sessions)
        servers.append(server)
        return (server, try await server.start())
    }

    private func sessions(_ ids: String...) -> [AgentStatusSession] {
        AgentStatusSession.list(
            from: ids.map {
                SessionState(
                    sessionId: $0, cwd: "/tmp/demo", lastActivity: Date(timeIntervalSince1970: 0))
            }, includeDetails: false)
    }

    private func request(
        _ port: Int, _ path: String = "/v1/status", method: String = "GET",
        authorization: String? = "Bearer secret", origin: String? = nil
    ) -> URLRequest {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        request.httpMethod = method
        request.timeoutInterval = 5
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.setValue(origin, forHTTPHeaderField: "Origin")
        return request
    }

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        return (data, try XCTUnwrap(response as? HTTPURLResponse))
    }

    private func status(_ request: URLRequest) async throws -> Int {
        try await send(request).1.statusCode
    }

    private static func decode(_ data: Data) throws -> AgentStatusSnapshot {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(AgentStatusSnapshot.self, from: data)
    }

    private final class EventStream {
        let statusCode: Int
        private let session: URLSession
        private var lines: AsyncLineSequence<URLSession.AsyncBytes>.AsyncIterator

        init(_ request: URLRequest) async throws {
            session = URLSession(configuration: .ephemeral)
            let (bytes, response) = try await session.bytes(for: request)
            statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            lines = bytes.lines.makeAsyncIterator()
        }

        func nextLine() async throws -> String? { try await lines.next() }

        func nextSnapshot() async throws -> AgentStatusSnapshot? {
            while let line = try await lines.next() {
                if line.hasPrefix("data: ") {
                    return try AgentStatusServerTests.decode(Data(line.dropFirst(6).utf8))
                }
            }
            return nil
        }

        func close() { session.invalidateAndCancel() }
    }

    // MARK: - Access rules

    func testStatusReturnsOneSnapshot() async throws {
        let (server, port) = try await makeServer(sessions("a"))
        let (data, response) = try await send(request(port))
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(response.value(forHTTPHeaderField: "Content-Type"), "application/json")
        let snapshot = try Self.decode(data)
        XCTAssertEqual(snapshot.v, 1)
        XCTAssertEqual(snapshot.instance, server.instance)
        XCTAssertEqual(snapshot.sessions.map(\.id), ["a"])
    }

    func testTokenIsRequired() async throws {
        let (_, port) = try await makeServer(sessions("a"))
        for bad in [nil, "", "Bearer", "Bearer wrong", "Bearer secret2", "secret"] {
            for path in ["/v1/status", "/v1/events"] {
                let (data, response) = try await send(request(port, path, authorization: bad))
                XCTAssertEqual(response.statusCode, 401, bad ?? "missing")
                XCTAssertTrue(data.isEmpty)
            }
        }
    }

    func testOriginIsRefusedEvenWithTheTokenAndNoCORSIsSent() async throws {
        let (_, port) = try await makeServer()
        for origin in ["http://127.0.0.1:\(port)", "https://example.com", "null"] {
            let (_, response) = try await send(request(port, origin: origin))
            XCTAssertEqual(response.statusCode, 403, origin)
            XCTAssertNil(response.value(forHTTPHeaderField: "Access-Control-Allow-Origin"))
        }
        let ok = try await send(request(port)).1
        XCTAssertNil(ok.value(forHTTPHeaderField: "Access-Control-Allow-Origin"))
    }

    func testMethodsAndPaths() async throws {
        let (_, port) = try await makeServer()
        for method in ["POST", "PUT", "DELETE", "HEAD", "OPTIONS"] {
            let code = try await status(request(port, method: method))
            XCTAssertEqual(code, 405, method)
        }
        for path in ["/", "/v1", "/v1/status/", "/v1/approve"] {
            let code = try await status(request(port, path))
            XCTAssertEqual(code, 404, path)
        }
        let withQuery = try await status(request(port, "/v1/status?x=1"))
        XCTAssertEqual(withQuery, 200)
    }

    func testNotReachableOnTheNetworkAddress() async throws {
        let (_, port) = try await makeServer()
        guard let address = Self.networkAddress() else { throw XCTSkip("no network address") }
        XCTAssertThrowsError(try RawSocket(host: address, port: port))
        XCTAssertNoThrow(try RawSocket(host: "127.0.0.1", port: port))
    }

    // MARK: - Streaming

    func testStreamSendsCurrentSnapshotOnConnectThenEachChange() async throws {
        let (server, port) = try await makeServer(sessions("a"))
        let stream = try await EventStream(request(port, "/v1/events"))
        defer { stream.close() }
        let first = try await stream.nextSnapshot()
        XCTAssertEqual(first?.sessions.map(\.id), ["a"])

        server.publish(sessions("a", "b"))
        let second = try await stream.nextSnapshot()
        XCTAssertEqual(second?.sessions.map(\.id), ["a", "b"])
        XCTAssertEqual(second?.seq, (first?.seq ?? 0) + 1)
    }

    func testBurstsAreGroupedAndUnchangedContentIsNotSent() async throws {
        let (server, port) = try await makeServer(sessions("a"))
        let stream = try await EventStream(request(port, "/v1/events"))
        defer { stream.close() }
        let first = try await stream.nextSnapshot()

        for id in ["1", "2", "3", "last"] { server.publish(sessions(id)) }
        let burst = try await stream.nextSnapshot()
        XCTAssertEqual(burst?.sessions.map(\.id), ["last"])

        server.publish(sessions("last"))
        try await Task.sleep(for: .milliseconds(120))
        server.publish(sessions("next"))
        let next = try await stream.nextSnapshot()
        XCTAssertEqual(next?.sessions.map(\.id), ["next"], "the unchanged publish was sent")
        XCTAssertEqual(next?.seq, (first?.seq ?? 0) + 2)
    }

    func testStatusNeverLagsBehindTheGroupingWindow() async throws {
        let (server, port) = try await makeServer { $0.groupingDelay = .seconds(60) }
        server.publish(sessions("a"))
        let snapshot = try Self.decode(try await send(request(port)).0)
        XCTAssertEqual(snapshot.sessions.map(\.id), ["a"])
    }

    func testHeartbeat() async throws {
        let (_, port) = try await makeServer { $0.heartbeat = .milliseconds(50) }
        let stream = try await EventStream(request(port, "/v1/events"))
        defer { stream.close() }
        _ = try await stream.nextSnapshot()
        let line = try await stream.nextLine()
        XCTAssertEqual(line, ": keep-alive")
    }

    func testReaderLimitAndSlotReuse() async throws {
        let (_, port) = try await makeServer { $0.maxReaders = 2 }
        let first = try await EventStream(request(port, "/v1/events"))
        let second = try await EventStream(request(port, "/v1/events"))
        defer { second.close() }
        XCTAssertEqual(first.statusCode, 200)
        XCTAssertEqual(second.statusCode, 200)
        let refused = try await status(request(port, "/v1/events"))
        XCTAssertEqual(refused, 503)
        let oneShot = try await status(request(port))
        XCTAssertEqual(oneShot, 200, "the limit is for streams only")

        first.close()
        for _ in 0..<50 {
            let retry = try await EventStream(request(port, "/v1/events"))
            defer { retry.close() }
            if retry.statusCode == 200 { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("a reader that hung up kept its slot")
    }

    func testUnauthenticatedConnectionsAreCappedAndReleased() async throws {
        let (_, port) = try await makeServer { $0.maxConnections = 2 }
        var idle = try (0..<2).map { _ in try RawSocket(host: "127.0.0.1", port: port) }
        XCTAssertEqual(idle.count, 2)
        do {
            let code = try await status(request(port))
            XCTFail("a connection over the cap was answered with \(code)")
        } catch {}

        idle = []
        for _ in 0..<50 {
            if let code = try? await status(request(port)) { return XCTAssertEqual(code, 200) }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("closed connections still counted against the cap")
    }

    func testPollingDuringABurstDoesNotSplitItForStreams() async throws {
        let (server, port) = try await makeServer { $0.groupingDelay = .milliseconds(500) }
        let stream = try await EventStream(request(port, "/v1/events"))
        defer { stream.close() }
        _ = try await stream.nextSnapshot()

        for id in ["1", "2"] {
            server.publish(sessions(id))
            let polled = try Self.decode(try await send(request(port)).0)
            XCTAssertEqual(polled.sessions.map(\.id), [id])
        }
        // Opened mid-window: gets "2" now, and must not get it again on the flush.
        let late = try await EventStream(request(port, "/v1/events"))
        defer { late.close() }
        let lateFirst = try await late.nextSnapshot()
        XCTAssertEqual(lateFirst?.sessions.map(\.id), ["2"])

        let burst = try await stream.nextSnapshot()
        XCTAssertEqual(burst?.sessions.map(\.id), ["2"], "a poll cut the burst short")
        server.publish(sessions("3"))
        let lateNext = try await late.nextSnapshot()
        XCTAssertEqual(lateNext?.sessions.map(\.id), ["3"], "the same content was sent twice")
    }

    func testDefaultLimitsMatchTheContract() {
        let configuration = AgentStatusServer.Configuration()
        XCTAssertEqual(configuration.host, "127.0.0.1")
        XCTAssertEqual(configuration.port, 51763)
        XCTAssertEqual(configuration.maxReaders, 8)
        XCTAssertEqual(configuration.maxConnections, 32)
        XCTAssertEqual(configuration.heartbeat, .seconds(15))
        XCTAssertEqual(configuration.groupingDelay, .milliseconds(100))
    }

    func testSlowReaderSkipsToTheNewestSnapshot() async throws {
        let (server, port) = try await makeServer { $0.groupingDelay = .milliseconds(1) }
        let slow = try RawSocket(host: "127.0.0.1", port: port)
        try slow.send(
            "GET /v1/events HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer secret\r\n\r\n")

        // ~1 MB each, far past what the kernel will buffer for a silent reader.
        let filler = String(repeating: "f", count: 1_000_000)
        let count = 60
        for index in 0..<count {
            server.publish(sessions(index == count - 1 ? "newest" : "n\(index)-\(filler)"))
            try await Task.sleep(for: .milliseconds(5))
        }
        let received = try slow.read(until: "\"newest\"")
        let frames = received.components(separatedBy: "data: ").count - 1
        XCTAssertLessThan(frames, 20, "a backlog was kept for a slow reader")
    }

    func testStopEndsStreamsAndStopsListening() async throws {
        let (server, port) = try await makeServer()
        let stream = try await EventStream(request(port, "/v1/events"))
        defer { stream.close() }
        _ = try await stream.nextSnapshot()
        await server.stop()
        let afterStop = try await stream.nextSnapshot()
        XCTAssertNil(afterStop)
        XCTAssertThrowsError(try RawSocket(host: "127.0.0.1", port: port))
        server.publish(sessions("late"))  // must be ignored, not crash
    }

    // MARK: - Service

    @MainActor
    private func makeService(
        port: Int = 0, subject: CurrentValueSubject<[SessionState], Never> = .init([])
    ) -> AgentStatusService {
        var configuration = AgentStatusServer.Configuration()
        configuration.port = port
        configuration.groupingDelay = .milliseconds(10)
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("hw2-\(UUID().uuidString)/Companion/status-token")
        addTeardownBlock {
            try? FileManager.default.removeItem(
                at: file.deletingLastPathComponent().deletingLastPathComponent())
        }
        try? FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data("secret".utf8).write(to: file)
        return AgentStatusService(
            sessions: subject.eraseToAnyPublisher(), includeDetails: false,
            configuration: configuration, tokenStore: AgentStatusService.tokenStore(fileURL: file))
    }

    @MainActor
    func testServiceFollowsTheSwitchAndMintsANewInstance() async throws {
        let service = makeService(
            subject: .init([SessionState(sessionId: "real", cwd: "/tmp/demo")]))
        XCTAssertEqual(service.status, .stopped)

        await service.setEnabled(true).value
        guard case .running(let port) = service.status else { return XCTFail("\(service.status)") }
        let first = try Self.decode(try await send(request(port)).0)
        XCTAssertEqual(first.sessions.map(\.id), ["real"])

        await service.setEnabled(false).value
        XCTAssertEqual(service.status, .stopped)
        XCTAssertThrowsError(try RawSocket(host: "127.0.0.1", port: port))

        await service.setEnabled(true).value
        guard case .running(let again) = service.status else { return XCTFail("\(service.status)") }
        let second = try Self.decode(try await send(request(again)).0)
        XCTAssertNotEqual(first.instance, second.instance)

        // Flicked quickly: the last position wins.
        service.setEnabled(false)
        service.setEnabled(true)
        await service.setEnabled(false).value
        XCTAssertEqual(service.status, .stopped)
    }

    @MainActor
    func testDetailsSwitchAppliesToAnOpenStream() async throws {
        let session = SessionState(
            sessionId: "s", cwd: "/tmp/demo",
            conversationInfo: ConversationInfo(
                summary: "the title", lastMessage: nil, lastMessageRole: nil, lastToolName: nil,
                firstUserMessage: nil, lastUserMessageDate: nil))
        let service = makeService(subject: .init([session]))
        await service.setEnabled(true).value
        guard case .running(let port) = service.status else { return XCTFail("\(service.status)") }
        let stream = try await EventStream(request(port, "/v1/events"))
        defer { stream.close() }

        let off = try await stream.nextSnapshot()
        XCTAssertEqual(off?.sessions.count, 1)
        XCTAssertNil(off?.sessions.first?.title)
        service.setIncludeDetails(true)
        let on = try await stream.nextSnapshot()
        XCTAssertEqual(on?.sessions.first?.title, "the title")
        service.setIncludeDetails(false)
        let offAgain = try await stream.nextSnapshot()
        XCTAssertNil(offAgain?.sessions.first?.title)
        await service.setEnabled(false).value
    }

    @MainActor
    func testPortInUseIsReportedAndRecoverable() async throws {
        let (holder, port) = try await makeServer()
        let service = makeService(port: port)
        await service.setEnabled(true).value
        XCTAssertEqual(service.status, .portInUse)

        await holder.stop()
        await service.setEnabled(false).value
        await service.setEnabled(true).value
        XCTAssertEqual(service.status, .running(port: port))
        await service.setEnabled(false).value
    }

    // MARK: - Token file

    @MainActor
    func testDoesNotRunWithoutAUsableTokenFile() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hw2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let unreadable = root.appendingPathComponent("status-token")
        try Data("secret".utf8).write(to: unreadable)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: unreadable.path)
        // Its folder is a plain file, so nothing can be saved there.
        let blocker = root.appendingPathComponent("blocker")
        try Data().write(to: blocker)
        let unwritable = blocker.appendingPathComponent("status-token")

        for file in [unreadable, unwritable] {
            var configuration = AgentStatusServer.Configuration()
            configuration.port = 0
            let service = AgentStatusService(
                sessions: Just([]).eraseToAnyPublisher(), includeDetails: false,
                configuration: configuration, tokenStore: AgentStatusService.tokenStore(fileURL: file))
            await service.setEnabled(true).value
            guard case .failed(let reason) = service.status else {
                XCTFail("\(service.status)")
                await service.setEnabled(false).value
                continue
            }
            XCTAssertTrue(reason.contains(file.path), reason)
        }
    }

    func testTokenFileIsPrivateStableAndSeparateFromTheGateway() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hw2-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("Companion/status-token")

        let token = AgentStatusService.tokenStore(fileURL: file).loadOrCreate()
        XCTAssertFalse(token.isEmpty)
        XCTAssertEqual(AgentStatusService.tokenStore(fileURL: file).loadOrCreate(), token)

        let mode = { (url: URL) in
            try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        }
        XCTAssertEqual(try mode(file), 0o600)
        XCTAssertEqual(try mode(file.deletingLastPathComponent()), 0o700)

        let store = AgentStatusService.tokenStore()
        XCTAssertNil(
            store.keychain.string(account: MCPSecretAccount.gatewayToken),
            "a Keychain migration could adopt the gateway's token")
        XCTAssertNotEqual(store.fileURL, GatewayTokenStore.canonicalURL)
        XCTAssertTrue(store.fileURL.path.hasSuffix("/Ghostwire/Companion/status-token"))
    }

    // MARK: - Settings wording

    func testSettingsWordsForEachStatus() {
        XCTAssertEqual(AgentStatusSection.presentation(.running(port: 51763)).severity, .ok)
        let taken = AgentStatusSection.presentation(.portInUse)
        XCTAssertEqual(taken.severity, .attention)
        XCTAssertTrue(taken.status.contains("in use"))
        XCTAssertNotNil(taken.remedy)
    }

    // MARK: - Raw socket

    private static func networkAddress() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        for entry in sequence(first: list, next: { $0?.pointee.ifa_next }) {
            guard let entry = entry?.pointee, let address = entry.ifa_addr,
                address.pointee.sa_family == UInt8(AF_INET),
                Int32(entry.ifa_flags) & IFF_LOOPBACK == 0, Int32(entry.ifa_flags) & IFF_UP != 0
            else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(
                address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                nil, 0, NI_NUMERICHOST) == 0
            else { continue }
            return String(cString: host)
        }
        return nil
    }

    private final class RawSocket {
        private let fd: Int32

        init(host: String, port: Int) throws {
            fd = socket(AF_INET, SOCK_STREAM, 0)
            var timeout = timeval(tv_sec: 5, tv_usec: 0)
            let size = socklen_t(MemoryLayout<timeval>.size)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, size)
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, size)
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = in_port_t(port).bigEndian
            inet_pton(AF_INET, host, &address.sin_addr)
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if result != 0 { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        }

        deinit { close(fd) }

        func send(_ text: String) throws {
            let sent = text.withCString { Darwin.send(fd, $0, strlen($0), 0) }
            if sent != text.utf8.count { throw POSIXError(.EIO) }
        }

        func read(until marker: String) throws -> String {
            var data = Data()
            var chunk = [UInt8](repeating: 0, count: 1 << 20)
            let needle = Data(marker.utf8)
            while data.range(of: needle) == nil {
                let count = recv(fd, &chunk, chunk.count, 0)
                if count <= 0 { throw POSIXError(.ETIMEDOUT) }
                data.append(contentsOf: chunk[0..<count])
            }
            return String(decoding: data, as: UTF8.self)
        }
    }
}
