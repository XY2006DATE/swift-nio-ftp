//===----------------------------------------------------------------------===//
//
// This source file is part of the NIOFTP open source project
//
// Licensed under Apache License v2.0
//
// See LICENSE.txt for license information
//
// SPDX-License-Identifier: Apache-2.0
//
//===----------------------------------------------------------------------===//

import Foundation
import NIOCore
import NIOFTP
import NIOFTPAsync
import NIOPosix
import NIOSSL
import XCTest

@testable import NIOFTPServer

/// Answers chosen commands itself and passes the rest on to the example server, to imitate
/// servers that lack a command or refuse a transfer.
private final class ScriptedReplies: ChannelInboundHandler {
    typealias InboundIn = FTPCommand
    typealias InboundOut = FTPCommand
    typealias OutboundOut = FTPReply

    /// A `nil` reply leaves the command unanswered.
    private let replies: [String: FTPReply?]

    init(_ replies: [String: FTPReply?]) {
        self.replies = replies
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if let reply = self.replies[self.unwrapInboundIn(data).verb] {
            if let reply {
                context.writeAndFlush(self.wrapOutboundOut(reply), promise: nil)
            }
        } else {
            context.fireChannelRead(data)
        }
    }
}

/// Regression tests for the problems found when integrating 0.1.0, run over FTP, explicit FTPS and
/// implicit FTPS. The failures were races, so each scenario is repeated.
final class FTPClientRegressionTests: XCTestCase {
    private enum Security: CaseIterable {
        case plain, explicit, implicit
    }

    /// Set NIOFTP_TEST_ITERATIONS to stress the races harder.
    private static let iterations =
        ProcessInfo.processInfo.environment["NIOFTP_TEST_ITERATIONS"].flatMap { Int($0) } ?? 40
    private static let payload = ByteBuffer(bytes: (0..<4096).map { UInt8(truncatingIfNeeded: $0) })

    private var root: URL!
    private var servers: [Channel] = []

    override func setUp() async throws {
        self.root = FileManager.default.temporaryDirectory
            .appendingPathComponent("NIOFTPRegressionTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
        try Data(Self.payload.readableBytesView).write(to: self.root.appendingPathComponent("file.bin"))
    }

    override func tearDown() async throws {
        for server in self.servers {
            try? await server.close().get()
        }
        self.servers = []
        try FileManager.default.removeItem(at: self.root)
    }

    /// Start a server that listens on 127.0.0.1 only, and return a configuration for it.
    private func startServer(
        _ security: Security,
        host: String = "127.0.0.1",
        replies: [String: FTPReply?] = [:]
    ) async throws -> FTPClient.Configuration {
        let root = self.root!
        let implicit = security == .implicit
        let context = security == .plain ? nil : try TestCertificates.serverContext()
        let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    if implicit, let context {
                        try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: context))
                    }
                    try channel.pipeline.syncOperations.addHandlers([
                        NIOFTPServerCodec(),
                        ScriptedReplies(replies),
                        FTPSessionHandler(root: root, tls: context, implicitTLS: implicit),
                    ])
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        self.servers.append(server)

        var configuration = FTPClient.Configuration(
            host: host,
            port: server.localAddress!.port!,
            connectTimeout: .seconds(5)
        )
        if security != .plain {
            configuration.tls = FTPClient.TLS(
                mode: implicit ? .implicit : .explicit,
                configuration: try TestCertificates.clientConfiguration(),
                // When connecting to "localhost" the name must come from `host` itself.
                serverHostname: host == "localhost" ? nil : "localhost"
            )
        }
        return configuration
    }

    private func assertReply(
        _ code: FTPReplyCode,
        _ message: String,
        line: UInt = #line,
        _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("\(message): expected a \(code) reply", line: line)
        } catch {
            XCTAssertEqual((error as? NIOFTPError)?.type, .negativeReply, "\(message): \(error)", line: line)
            XCTAssertEqual((error as? NIOFTPError)?.reply?.code, code, message, line: line)
        }
    }

    /// The session still works: list, download and upload on the same control connection.
    private func assertUsable(_ client: FTPClient, _ message: String, line: UInt = #line) async throws {
        let names = try await client.listNames()
        XCTAssertTrue(names.contains("file.bin"), message, line: line)
        let downloaded = try await client.download("file.bin")
        XCTAssertEqual(downloaded, Self.payload, message, line: line)
        try await client.upload(Self.payload, to: "upload.bin")
        let size = try await client.size(of: "upload.bin")
        XCTAssertEqual(size, UInt64(Self.payload.readableBytes), message, line: line)
    }

    // MARK: - Refused transfers

    func testRefusedRESTLeavesSessionUsable() async throws {
        for security in Security.allCases {
            let configuration = try await self.startServer(security)
            try await FTPClient.withConnection(to: configuration) { client in
                for _ in 0..<Self.iterations {
                    await self.assertReply(.commandNotImplemented, "\(security)") {
                        try await client.download("file.bin", offset: 731) { _ in }
                    }
                }
                try await self.assertUsable(client, "\(security)")
            }
        }
    }

    func testMissingFileLeavesSessionUsable() async throws {
        for security in Security.allCases {
            let configuration = try await self.startServer(security)
            try await FTPClient.withConnection(to: configuration) { client in
                for _ in 0..<Self.iterations {
                    await self.assertReply(.fileUnavailable, "\(security)") {
                        _ = try await client.download("missing.bin")
                    }
                }
                try await self.assertUsable(client, "\(security)")
            }
        }
    }

    func testUnsupportedMLSDLeavesSessionUsable() async throws {
        for security in Security.allCases {
            let configuration = try await self.startServer(
                security,
                replies: ["MLSD": FTPReply(code: .syntaxError, "Unknown command.")]
            )
            try await FTPClient.withConnection(to: configuration) { client in
                for _ in 0..<Self.iterations {
                    await self.assertReply(.syntaxError, "\(security)") {
                        _ = try await client.list()
                    }
                    // What a caller does next: fall back to LIST.
                    let listing = try await client.rawList()
                    XCTAssertTrue(listing.contains("file.bin"), "\(security)")
                }
                try await self.assertUsable(client, "\(security)")
            }
        }
    }

    func testTransientRefusalOfUploadKeepsReplyCode() async throws {
        for security in Security.allCases {
            let configuration = try await self.startServer(
                security,
                replies: ["APPE": FTPReply(code: .insufficientStorage, "Disk full.")]
            )
            try await FTPClient.withConnection(to: configuration) { client in
                for _ in 0..<Self.iterations {
                    await self.assertReply(.insufficientStorage, "\(security)") {
                        try await client.upload(Self.payload, to: "log.bin", append: true)
                    }
                }
                try await self.assertUsable(client, "\(security)")
            }
        }
    }

    /// Some servers do not accept the data connection until the transfer starts, so when they
    /// refuse the transfer the TLS handshake on the data connection has never been answered.
    func testRefusalWhileDataHandshakeIsUnanswered() async throws {
        let silent = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .bind(host: "127.0.0.1", port: 0).get()
        self.servers.append(silent)
        for security in Security.allCases {
            let configuration = try await self.startServer(
                security,
                replies: [
                    "EPSV": .enteringExtendedPassiveMode(port: silent.localAddress!.port!),
                    "RETR": FTPReply(code: .fileUnavailable, "No such file."),
                ]
            )
            try await FTPClient.withConnection(to: configuration) { client in
                for _ in 0..<5 {
                    await self.assertReply(.fileUnavailable, "\(security)") {
                        _ = try await client.download("file.bin")
                    }
                }
                let directory = try await client.currentDirectory()
                XCTAssertEqual(directory, "/")
            }
        }
    }

    // MARK: - Control connection loss, errors and cancellation

    /// Lose the control connection while RETR is unanswered, and after `150` with the data
    /// connection still open.
    func testControlConnectionLossDuringTransfer() async throws {
        let replies: [FTPReply?] = [nil, FTPReply(code: .fileStatusOK, "Opening.")]
        for security in Security.allCases {
            for reply in replies {
                let configuration = try await self.startServer(security, replies: ["RETR": reply])
                for _ in 0..<10 {
                    let client = try await FTPClient.connect(to: configuration)
                    let task = Task { try await client.download("file.bin") { _ in } }
                    try await Task.sleep(nanoseconds: 5_000_000)
                    try await client.close()
                    do {
                        try await task.value
                        XCTFail("\(security): expected the download to fail")
                    } catch {
                        XCTAssertEqual((error as? NIOFTPError)?.type, .connectionClosed, "\(security): \(error)")
                    }
                }
            }
        }
    }

    func testThrowingChunkHandlerLeavesSessionUsable() async throws {
        struct Stop: Error {}
        for security in Security.allCases {
            let configuration = try await self.startServer(security)
            try await FTPClient.withConnection(to: configuration) { client in
                for _ in 0..<Self.iterations {
                    do {
                        try await client.download("file.bin") { _ in throw Stop() }
                        XCTFail("expected Stop")
                    } catch is Stop {
                        // Expected.
                    }
                }
                try await self.assertUsable(client, "\(security)")
            }
        }
    }

    func testCancelledDownloadLeavesSessionUsable() async throws {
        // Larger than the socket buffers, so the server is still sending when the task is cancelled.
        let big = Data(repeating: 7, count: 32 * 1024 * 1024)
        try big.write(to: self.root.appendingPathComponent("big.bin"))
        for security in Security.allCases {
            let configuration = try await self.startServer(security)
            try await FTPClient.withConnection(to: configuration) { client in
                for _ in 0..<3 {
                    let (started, signal) = AsyncStream<Void>.makeStream()
                    let task = Task {
                        try await client.download("big.bin") { _ in
                            signal.yield()
                            try? await Task.sleep(nanoseconds: 1_000_000)
                        }
                    }
                    for await _ in started { break }
                    task.cancel()
                    do {
                        try await task.value
                        XCTFail("\(security): a cancelled download must not look complete")
                    } catch {
                        XCTAssertTrue(error is CancellationError, "\(security): \(error)")
                    }
                }
                try await self.assertUsable(client, "\(security)")
            }
        }
    }

    func testCancellationAtArbitraryPoints() async throws {
        for security in Security.allCases {
            let configuration = try await self.startServer(security)
            try await FTPClient.withConnection(to: configuration) { client in
                for step in 0..<Self.iterations {
                    let task = Task { try await client.download("file.bin", offset: step % 2 == 0 ? 0 : 731) { _ in } }
                    try await Task.sleep(nanoseconds: UInt64(step) * 50_000)
                    task.cancel()
                    _ = await task.result
                }
                try await self.assertUsable(client, "\(security)")
            }
        }
    }

    // MARK: - Host names with several addresses

    /// "localhost" is both ::1 and 127.0.0.1, and the server listens only on the latter.
    func testLocalhostWithIPv4OnlyServer() async throws {
        for security in Security.allCases {
            let configuration = try await self.startServer(security, host: "localhost")
            for _ in 0..<Self.iterations {
                let client = try await FTPClient.connect(to: configuration)
                XCTAssertEqual(client.channel.remoteAddress?.ipAddress, "127.0.0.1")
                let names = try await client.listNames()
                XCTAssertTrue(names.contains("file.bin"))
                try await client.quit()
            }
        }
    }
}
