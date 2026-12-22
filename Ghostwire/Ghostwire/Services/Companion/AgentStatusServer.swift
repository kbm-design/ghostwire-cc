//
//  AgentStatusServer.swift
//  Ghostwire
//
//  HW-2: read-only agent status over localhost HTTP.
//
//    GET /v1/status   one snapshot as JSON
//    GET /v1/events   server-sent events, a whole snapshot per change
//
//  Separate from GatewayHTTPListener on purpose: that one speaks MCP and only
//  runs when MCP servers exist. There is no route here that changes anything,
//  and there must not be one — approvals stay on the hook socket.
//
//  CONCURRENCY. Every mutable property is touched only on `loop`; the listening
//  socket and all of its connections are pinned to that same loop.
//

import Foundation
import os
@preconcurrency import NIOCore
@preconcurrency import NIOHTTP1
@preconcurrency import NIOPosix

final class AgentStatusServer: @unchecked Sendable {
    struct Configuration: Sendable {
        /// Loopback only. Not configurable: nothing off this Mac may connect.
        let host = "127.0.0.1"
        var port = 51763
        var groupingDelay: TimeAmount = .milliseconds(100)
        var heartbeat: TimeAmount = .seconds(15)
        var requestTimeout: TimeAmount = .seconds(10)
        var maxReaders = 8
        /// Everything accepted, signed in or not, so half-open connections
        /// can't use up the app's file descriptors.
        var maxConnections = 32
    }

    static let log = Logger(subsystem: "com.ghostwire.notch", category: "agent-status")

    let instance = UUID().uuidString

    private let configuration: Configuration
    private let expectedAuthorization: String
    // The process-wide group: it is never shut down, so a publish that races
    // `stop()` lands on a live loop and is ignored instead of trapping.
    private let loop: EventLoop = MultiThreadedEventLoopGroup.singleton.next()

    // Loop-confined.
    private var listening: Channel?
    private var stopped = false
    private var connections: [ObjectIdentifier: Channel] = [:]
    private var readers: [ObjectIdentifier: Reader] = [:]
    private var seq = 1
    private var current: [AgentStatusSession]
    private var pending: [AgentStatusSession]?
    private var flush: Scheduled<Void>?
    private var heartbeat: RepeatedTask?

    private final class Reader {
        let channel: Channel
        var isWriting = false
        /// Something newer than what it was last given. Only a flag: a slow
        /// reader gets the current snapshot when it catches up, never a backlog.
        var isBehind = false
        var lastSent: [AgentStatusSession]?
        init(channel: Channel) { self.channel = channel }
    }

    init(
        configuration: Configuration = Configuration(),
        token: String,
        sessions: [AgentStatusSession] = []
    ) {
        self.configuration = configuration
        self.expectedAuthorization = "Bearer \(token)"
        self.current = sessions
    }

    // MARK: - Lifecycle

    /// Binds, and returns the bound port. Throws if the port is taken; it never
    /// falls back to another one, because readers would have no way to find it.
    @discardableResult
    func start() async throws -> Int {
        let channel = try await ServerBootstrap(group: loop)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                self.track(channel)
                // One request per connection. Without pipelining assistance NIO
                // keeps reading during a stream, so a reader that hangs up is
                // noticed straight away and gives its slot back.
                return channel.pipeline.configureHTTPServerPipeline(withPipeliningAssistance: false)
                    .flatMap { channel.pipeline.addHandler(RequestHandler(server: self)) }
            }
            .bind(host: configuration.host, port: configuration.port)
            .get()

        let port = channel.localAddress?.port ?? configuration.port
        try await loop.submit {
            self.listening = channel
            self.heartbeat = self.loop.scheduleRepeatedTask(
                initialDelay: self.configuration.heartbeat, delay: self.configuration.heartbeat
            ) { _ in self.sendHeartbeat() }
        }.get()
        Self.log.info("agent status listening on 127.0.0.1:\(port, privacy: .public)")
        return port
    }

    /// Stops listening and ends every open stream.
    func stop() async {
        let closing = try? await loop.submit { () -> [EventLoopFuture<Void>] in
            self.stopped = true
            self.flush?.cancel()
            self.heartbeat?.cancel()
            for reader in self.readers.values {
                reader.channel.writeAndFlush(HTTPServerResponsePart.end(nil), promise: nil)
            }
            let channels = [self.listening].compactMap { $0 } + Array(self.connections.values)
            self.listening = nil
            return channels.map { $0.close().recover { _ in } }
        }.get()
        for future in closing ?? [] { try? await future.get() }
        Self.log.info("agent status stopped")
    }

    // MARK: - Publishing

    /// Safe from any thread. Bursts are grouped: the first change opens a window
    /// and whatever is newest when it closes goes out once.
    func publish(_ sessions: [AgentStatusSession]) {
        loop.execute {
            guard !self.stopped else { return }
            self.pending = sessions
            guard self.flush == nil else { return }
            self.flush = self.loop.scheduleTask(in: self.configuration.groupingDelay) {
                self.flush = nil
                self.commitPending()
                for reader in self.readers.values { self.sendSnapshot(to: reader) }
            }
        }
    }

    /// Makes the newest content current without sending it to open streams, so a
    /// request can read it early and the grouping window still runs its course.
    private func commitPending() {
        guard let next = pending else { return }
        pending = nil
        guard next != current else { return }
        current = next
        seq += 1
    }

    private func encodedSnapshot() -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let snapshot = AgentStatusSnapshot(
            v: AgentStatusSnapshot.version, instance: instance, seq: seq,
            sentAt: Date(), sessions: current)
        // Strings, ints, bools and finite dates only — this cannot fail.
        return (try? encoder.encode(snapshot)) ?? Data()
    }

    // MARK: - Streams

    private func sendSnapshot(to reader: Reader) {
        guard !reader.isWriting else {
            reader.isBehind = true
            return
        }
        reader.isBehind = false
        guard reader.lastSent != current else { return }
        reader.lastSent = current
        write(Data("data: ".utf8) + encodedSnapshot() + Data("\n\n".utf8), to: reader)
    }

    private func sendHeartbeat() {
        for reader in readers.values where !reader.isWriting {
            write(Data(": keep-alive\n\n".utf8), to: reader)
        }
    }

    /// One write in flight per reader; its completion means the socket took it.
    private func write(_ data: Data, to reader: Reader) {
        reader.isWriting = true
        let buffer = reader.channel.allocator.buffer(bytes: data)
        reader.channel.writeAndFlush(HTTPServerResponsePart.body(.byteBuffer(buffer)))
            .whenComplete { result in
                reader.isWriting = false
                guard case .success = result else {
                    reader.channel.close(promise: nil)
                    return
                }
                if reader.isBehind { self.sendSnapshot(to: reader) }
            }
    }

    private func track(_ channel: Channel) {
        guard !stopped, connections.count < configuration.maxConnections else {
            channel.close(promise: nil)
            return
        }
        let id = ObjectIdentifier(channel)
        connections[id] = channel
        channel.closeFuture.whenComplete { _ in
            self.connections[id] = nil
            self.readers[id] = nil
        }
        // Nobody holds a connection open without asking for something.
        let timeout = loop.scheduleTask(in: configuration.requestTimeout) {
            if self.readers[id] == nil { channel.close(promise: nil) }
        }
        channel.closeFuture.whenComplete { _ in timeout.cancel() }
    }

    // MARK: - Requests

    fileprivate func handle(_ head: HTTPRequestHead, on channel: Channel) {
        // Browsers attach Origin; native readers don't. Refusing it outright,
        // and never sending CORS headers, keeps web pages out.
        guard !head.headers.contains(name: "Origin") else {
            return respond(.forbidden, on: channel)
        }
        let authorization = head.headers["Authorization"]
        guard authorization.count == 1,
            GatewayAuth.constantTimeEquals(authorization[0], expectedAuthorization)
        else {
            return respond(.unauthorized, headers: [("WWW-Authenticate", "Bearer")], on: channel)
        }

        let path = head.uri.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)[0]
        guard path == "/v1/status" || path == "/v1/events" else {
            return respond(.notFound, on: channel)
        }
        guard head.method == .GET else {
            return respond(.methodNotAllowed, headers: [("Allow", "GET")], on: channel)
        }

        commitPending()  // never answer with something already known to be stale
        if path == "/v1/status" {
            respond(
                .ok, headers: [("Content-Type", "application/json")],
                body: encodedSnapshot(), on: channel)
        } else {
            openStream(on: channel)
        }
    }

    private func openStream(on channel: Channel) {
        guard readers.count < configuration.maxReaders else {
            return respond(.serviceUnavailable, on: channel)
        }
        let head = HTTPResponseHead(
            version: .http1_1, status: .ok,
            headers: [
                "Content-Type": "text/event-stream",
                "Cache-Control": "no-store",
                "Connection": "close",
            ])
        channel.write(HTTPServerResponsePart.head(head), promise: nil)
        let reader = Reader(channel: channel)
        readers[ObjectIdentifier(channel)] = reader
        sendSnapshot(to: reader)
    }

    private func respond(
        _ status: HTTPResponseStatus, headers extra: [(String, String)] = [],
        body: Data = Data(), on channel: Channel
    ) {
        var headers = HTTPHeaders(extra)
        headers.add(name: "Content-Length", value: String(body.count))
        headers.add(name: "Cache-Control", value: "no-store")
        headers.add(name: "Connection", value: "close")
        channel.write(
            HTTPServerResponsePart.head(
                HTTPResponseHead(version: .http1_1, status: status, headers: headers)),
            promise: nil)
        channel.write(
            HTTPServerResponsePart.body(.byteBuffer(channel.allocator.buffer(bytes: body))),
            promise: nil)
        channel.writeAndFlush(HTTPServerResponsePart.end(nil))
            .whenComplete { _ in channel.close(promise: nil) }
    }
}

// MARK: - NIO bridge

private final class RequestHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart

    private let server: AgentStatusServer
    private var head: HTTPRequestHead?
    private var answered = false

    init(server: AgentStatusServer) { self.server = server }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !answered else { return }
        switch unwrapInboundIn(data) {
        case .head(let head): self.head = head
        case .body: break  // no route takes a body; never buffer one
        case .end:
            guard let head else { return }
            answered = true
            server.handle(head, on: context.channel)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}
