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

import NIOConcurrencyHelpers
import NIOCore
import NIOEmbedded
import XCTest

@testable import NIOFTP

/// Records inbound errors. Used to observe errors surfaced via `fireErrorCaught`.
private final class ErrorRecorder: ChannelInboundHandler {
    typealias InboundIn = Any
    private(set) var errors: [Error] = []

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        self.errors.append(error)
    }
}

final class NIOFTPClientHandlerTests: XCTestCase {
    private var channel: EmbeddedChannel!
    private var greeting: EventLoopPromise<FTPReply>!

    override func setUp() {
        self.channel = EmbeddedChannel()
        self.greeting = self.channel.eventLoop.makePromise()
        XCTAssertNoThrow(
            try self.channel.pipeline.syncOperations.addHandler(NIOFTPClientHandler(greetingPromise: self.greeting))
        )
        XCTAssertNoThrow(try self.channel.connect(to: .init(ipAddress: "127.0.0.1", port: 21)).wait())
    }

    override func tearDown() {
        _ = try? self.channel.finish()
        self.channel = nil
        self.greeting = nil
    }

    private func receive(_ text: String) throws {
        try self.channel.writeInbound(ByteBuffer(string: text))
    }

    private func sent() throws -> [String] {
        var lines: [String] = []
        while let buffer = try self.channel.readOutbound(as: ByteBuffer.self) {
            lines.append(String(buffer: buffer))
        }
        return lines
    }

    private func send(
        _ command: FTPCommand,
        preliminary: (@Sendable (FTPReply) -> Void)? = nil
    ) -> EventLoopFuture<FTPReply> {
        self.channel.sendFTPCommand(command, preliminaryReplyHandler: preliminary)
    }

    func testCommandsWaitForGreetingAndRunOneAtATime() throws {
        let user = self.send(.user("alice"))
        let pass = self.send(.pass("pw"))
        XCTAssertEqual(try self.sent(), [])

        try self.receive("220-Welcome\r\n220 Ready\r\n")
        XCTAssertEqual(try self.greeting.futureResult.wait().lines, ["Welcome", "Ready"])
        XCTAssertEqual(try self.sent(), ["USER alice\r\n"])

        try self.receive("331 Need password\r\n")
        XCTAssertEqual(try user.wait().code, .userNameOKNeedPassword)
        XCTAssertEqual(try self.sent(), ["PASS pw\r\n"])

        try self.receive("230 Logged in\r\n")
        XCTAssertEqual(try pass.wait().code, .userLoggedIn)
        XCTAssertEqual(try self.sent(), [])
    }

    func testDelayedGreeting() throws {
        try self.receive("120 Wait a minute\r\n")
        let noop = self.send(.noop)
        XCTAssertEqual(try self.sent(), [])
        try self.receive("220 Ready\r\n200 ok\r\n")
        XCTAssertEqual(try self.sent(), ["NOOP\r\n"])
        XCTAssertEqual(try noop.wait().code, .commandOK)
    }

    func testPreliminaryRepliesAndNegativeFinalReplies() throws {
        try self.receive("220 Ready\r\n")
        let preliminaries = NIOLockedValueBox<[FTPReply]>([])
        let retr = self.send(.retr("f")) { reply in preliminaries.withLockedValue { $0.append(reply) } }
        XCTAssertEqual(try self.sent(), ["RETR f\r\n"])

        try self.receive("150 Opening\r\n")
        XCTAssertEqual(preliminaries.withLockedValue { $0.map(\.code) }, [.fileStatusOK])
        try self.receive("451 Local error\r\n")
        let reply = try retr.wait()
        XCTAssertEqual(reply.code, .actionAbortedLocalError)
        XCTAssertThrowsError(try reply.requirePositive()) {
            XCTAssertEqual(($0 as? NIOFTPError)?.type, .negativeReply)
        }
    }

    func testAbortIsSentImmediately() throws {
        try self.receive("220 Ready\r\n")
        let retr = self.send(.retr("big"))
        let abor = self.send(.abor)
        XCTAssertEqual(try self.sent(), ["RETR big\r\n", "ABOR\r\n"])
        try self.receive("150 Opening\r\n426 Aborted\r\n226 Abort ok\r\n")
        XCTAssertEqual(try retr.wait().code, .connectionClosedTransferAborted)
        XCTAssertEqual(try abor.wait().code, .closingDataConnection)
    }

    func testGreetingRefused() throws {
        let noop = self.send(.noop)
        try self.receive("421 Too many users\r\n")
        XCTAssertThrowsError(try self.greeting.futureResult.wait()) {
            XCTAssertEqual(($0 as? NIOFTPError)?.type, .serviceNotAvailable)
            XCTAssertEqual(($0 as? NIOFTPError)?.reply?.code, .serviceNotAvailable)
        }
        XCTAssertThrowsError(try noop.wait())
        XCTAssertFalse(self.channel.isActive)
    }

    func testConnectionCloseFailsOutstandingCommands() throws {
        try self.receive("220 Ready\r\n")
        let first = self.send(.noop)
        let second = self.send(.pwd)
        self.channel.pipeline.fireChannelInactive()
        for future in [first, second] {
            XCTAssertThrowsError(try future.wait()) {
                XCTAssertEqual(($0 as? NIOFTPError)?.type, .connectionClosed)
            }
        }
        XCTAssertThrowsError(try self.send(.noop).wait())
    }

    func testUnexpectedReplyIsFatal() throws {
        let recorder = ErrorRecorder()
        try self.channel.pipeline.syncOperations.addHandler(recorder)
        try self.receive("220 Ready\r\n")
        try self.receive("200 Nobody asked\r\n")
        XCTAssertEqual((recorder.errors.first as? NIOFTPError)?.type, .unexpectedReply)
        XCTAssertFalse(self.channel.isActive)
    }

    func testInjectionIsRefusedWithoutWriting() throws {
        let recorder = ErrorRecorder()
        try self.channel.pipeline.syncOperations.addHandler(recorder)
        try self.receive("220 Ready\r\n")
        let bad = self.send(.dele("x\r\nRMD /"))
        XCTAssertThrowsError(try bad.wait())
        XCTAssertEqual(try self.sent(), [])
    }
}

final class NIOFTPServerCodecTests: XCTestCase {
    func testDecodesCommandsAndReportsInvalidOnesWithoutClosing() throws {
        let channel = EmbeddedChannel()
        let recorder = ErrorRecorder()
        try channel.pipeline.syncOperations.addHandlers([NIOFTPServerCodec(), recorder])
        try channel.connect(to: .init(ipAddress: "127.0.0.1", port: 21)).wait()

        try channel.writeInbound(ByteBuffer(string: "USER bob\r\n\r\nRETR\r\nPA"))
        XCTAssertEqual(try channel.readInbound(as: FTPCommand.self), .user("bob"))
        XCTAssertNil(try channel.readInbound(as: FTPCommand.self))
        XCTAssertEqual((recorder.errors.first as? NIOFTPError)?.type, .invalidCommand)

        try channel.writeInbound(ByteBuffer(string: "SS pw\r\n"))
        XCTAssertEqual(try channel.readInbound(as: FTPCommand.self), .pass("pw"))
        XCTAssertTrue(channel.isActive)
        _ = try channel.finish()
    }

    func testStripsTelnetInterruptBeforeABOR() throws {
        let channel = EmbeddedChannel(handler: NIOFTPServerCodec())
        var buffer = ByteBuffer(bytes: [0xFF, 0xF4, 0xFF, 0xF2])
        buffer.writeString("ABOR\r\n")
        try channel.writeInbound(buffer)
        XCTAssertEqual(try channel.readInbound(as: FTPCommand.self), .abor)
        _ = try channel.finish()
    }

    func testEncodesReplies() throws {
        let channel = EmbeddedChannel(handler: NIOFTPServerCodec())
        try channel.writeOutbound(FTPReply(code: .serviceReady, "Hi"))
        try channel.writeOutbound(FTPReply(code: .systemStatus, lines: ["Features:", " SIZE", "211 looks final", "End"]))
        XCTAssertEqual(String(buffer: try channel.readOutbound(as: ByteBuffer.self)!), "220 Hi\r\n")
        XCTAssertEqual(
            String(buffer: try channel.readOutbound(as: ByteBuffer.self)!),
            "211-Features:\r\n SIZE\r\n 211 looks final\r\n211 End\r\n"
        )
        _ = try channel.finish()
    }

    func testClientAndServerRoundTrip() throws {
        // Replies encoded by the server codec parse back to the same value.
        let replies = [
            FTPReply(code: .systemStatus, lines: ["Features:", " SIZE", "211 looks final", "End"]),
            FTPReply.enteringPassiveMode(FTPHostPort(host: "10.1.2.3", port: 40000)),
        ]
        var parser = FTPReplyParser()
        for reply in replies {
            var buffer = ByteBuffer()
            try buffer.writeFTPReply(reply)
            parser.append(bytes: &buffer)
            var parsed = try XCTUnwrap(try parser.nextReply())
            // Leading-space padding of digit lines is the one non-round-tripping detail.
            parsed.lines = parsed.lines.map { $0.hasPrefix(" 2") ? String($0.dropFirst()) : $0 }
            XCTAssertEqual(parsed, reply)
        }
    }
}

final class FTPDataCollectorTests: XCTestCase {
    func testCollectsUntilClose() throws {
        let channel = EmbeddedChannel()
        let promise = channel.eventLoop.makePromise(of: ByteBuffer.self)
        try channel.pipeline.syncOperations.addHandler(FTPDataCollector(promise: promise))
        try channel.connect(to: .init(ipAddress: "127.0.0.1", port: 20)).wait()
        try channel.writeInbound(ByteBuffer(string: "hello "))
        try channel.writeInbound(ByteBuffer(string: "world"))
        _ = try channel.finish()
        XCTAssertEqual(String(buffer: try promise.futureResult.wait()), "hello world")
    }

    func testFailsWhenTooLarge() throws {
        let channel = EmbeddedChannel()
        let promise = channel.eventLoop.makePromise(of: ByteBuffer.self)
        try channel.pipeline.syncOperations.addHandler(FTPDataCollector(promise: promise, maximumSize: 4))
        try channel.connect(to: .init(ipAddress: "127.0.0.1", port: 20)).wait()
        try channel.writeInbound(ByteBuffer(string: "too much"))
        XCTAssertThrowsError(try promise.futureResult.wait()) {
            XCTAssertEqual(($0 as? NIOFTPError)?.type, .dataTooLarge)
        }
        _ = try? channel.finish()
    }
}
