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
import XCTest

@testable import NIOFTPServer

/// End-to-end tests of ``FTPClient`` against the example server over real sockets.
final class FTPClientTests: XCTestCase {
    private var root: URL!
    private var server: Channel!

    override func setUp() async throws {
        self.root = FileManager.default.temporaryDirectory
            .appendingPathComponent("NIOFTPTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
        let root = self.root!
        self.server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandlers([
                        NIOFTPServerCodec(),
                        FTPSessionHandler(root: root),
                    ])
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
    }

    override func tearDown() async throws {
        try await self.server.close().get()
        try FileManager.default.removeItem(at: self.root)
    }

    private var configuration: FTPClient.Configuration {
        FTPClient.Configuration(host: "127.0.0.1", port: self.server.localAddress!.port!)
    }

    private func randomBuffer(count: Int) -> ByteBuffer {
        ByteBuffer(bytes: (0..<count).map { _ in UInt8.random(in: 0...255) })
    }

    private func assertNegativeReply(
        _ code: FTPReplyCode,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("expected a \(code) reply", file: file, line: line)
        } catch let error as NIOFTPError {
            XCTAssertEqual(error.type, .negativeReply, file: file, line: line)
            XCTAssertEqual(error.reply?.code, code, file: file, line: line)
        } catch {
            XCTFail("unexpected error \(error)", file: file, line: line)
        }
    }

    func testLoginAndDirectories() async throws {
        try await FTPClient.withConnection(to: self.configuration) { client in
            XCTAssertEqual(client.greeting.code, .serviceReady)
            let value1 = try await client.currentDirectory()
            XCTAssertEqual(value1, "/")

            let value2 = try await client.makeDirectory("a \"quoted\" dir")
            XCTAssertEqual(value2, "/a \"quoted\" dir")
            try await client.changeDirectory("a \"quoted\" dir")
            let value3 = try await client.currentDirectory()
            XCTAssertEqual(value3, "/a \"quoted\" dir")
            try await client.changeToParentDirectory()
            let value4 = try await client.currentDirectory()
            XCTAssertEqual(value4, "/")

            try await client.removeDirectory("a \"quoted\" dir")
            await self.assertNegativeReply(.fileUnavailable) {
                try await client.changeDirectory("a \"quoted\" dir")
            }
            let value5 = try await client.features().contains("MLSD")
            XCTAssertTrue(value5)
        }
    }

    func testUploadDownloadRoundTrip() async throws {
        let payload = self.randomBuffer(count: 3 * 1024 * 1024 + 7)
        try await FTPClient.withConnection(to: self.configuration) { client in
            try await client.upload(payload, to: "blob.bin")
            let value6 = try await client.size(of: "blob.bin")
            XCTAssertEqual(value6, UInt64(payload.readableBytes))
            let value7 = try await client.download("blob.bin")
            XCTAssertEqual(value7, payload)

            var streamed = ByteBuffer()
            var chunks = 0
            try await client.download("blob.bin") { chunk in
                var chunk = chunk
                streamed.writeBuffer(&chunk)
                chunks += 1
            }
            XCTAssertEqual(streamed, payload)
            XCTAssertGreaterThan(chunks, 1)
        }
        let onDisk = try Data(contentsOf: self.root.appendingPathComponent("blob.bin"))
        XCTAssertEqual(onDisk, Data(payload.readableBytesView))
    }

    func testStreamingUploadAndAppend() async throws {
        try await FTPClient.withConnection(to: self.configuration) { client in
            try await client.upload(to: "log.txt") { writer in
                for line in ["one\n", "two\n"] {
                    try await writer.write(ByteBuffer(string: line))
                }
            }
            try await client.upload(ByteBuffer(string: "three\n"), to: "log.txt", append: true)
            let value8 = try await client.download("log.txt")
            XCTAssertEqual(String(buffer: value8), "one\ntwo\nthree\n")
        }
    }

    func testListingsRenameAndDelete() async throws {
        try await FTPClient.withConnection(to: self.configuration) { client in
            try await client.upload(ByteBuffer(string: "12345"), to: "file.txt")
            try await client.makeDirectory("sub")

            let entries = try await client.list()
            XCTAssertEqual(entries.map(\.name).sorted(), ["file.txt", "sub"])
            XCTAssertEqual(entries.first { $0.name == "file.txt" }?.size, 5)
            XCTAssertEqual(entries.first { $0.name == "sub" }?.isDirectory, true)
            let value9 = try await client.listNames().sorted()
            XCTAssertEqual(value9, ["file.txt", "sub"])
            let value10 = try await client.rawList().contains("file.txt")
            XCTAssertTrue(value10)

            try await client.rename("file.txt", to: "sub/moved.txt")
            let value11 = try await client.list("sub").map(\.name)
            XCTAssertEqual(value11, ["moved.txt"])
            let value12 = try await client.modificationTime(of: "sub/moved.txt").count
            XCTAssertEqual(value12, 14)

            try await client.delete("sub/moved.txt")
            let value13 = try await client.list("sub")
            XCTAssertEqual(value13, [])
            await self.assertNegativeReply(.fileUnavailable) {
                try await client.rename("nope", to: "x")
            }
        }
    }

    func testErrorsLeaveTheConnectionUsable() async throws {
        var configuration = self.configuration
        configuration.maximumBufferedTransferSize = 10
        try await FTPClient.withConnection(to: configuration) { client in
            await self.assertNegativeReply(.fileUnavailable) {
                _ = try await client.download("missing")
            }

            try await client.upload(ByteBuffer(string: String(repeating: "x", count: 100)), to: "big.txt")
            do {
                _ = try await client.download("big.txt")
                XCTFail("expected dataTooLarge")
            } catch let error as NIOFTPError {
                XCTAssertEqual(error.type, .dataTooLarge)
            }

            // The example server does not implement REST.
            await self.assertNegativeReply(.commandNotImplemented) {
                try await client.download("big.txt", offset: 10) { _ in }
            }

            // Still in sync: the reply to each command is the right one.
            let value14 = try await client.currentDirectory()
            XCTAssertEqual(value14, "/")
            let value15 = try await client.size(of: "big.txt")
            XCTAssertEqual(value15, 100)
        }
    }

    func testConcurrentCallsAreSerialized() async throws {
        let client = try await FTPClient.connect(to: self.configuration)
        let payloads = (0..<8).map { self.randomBuffer(count: 64 * 1024 + $0) }

        try await withThrowingTaskGroup(of: Void.self) { group in
            for (index, payload) in payloads.enumerated() {
                group.addTask { try await client.upload(payload, to: "f\(index)") }
            }
            try await group.waitForAll()
        }
        let downloaded = try await withThrowingTaskGroup(of: (Int, ByteBuffer).self) { group in
            for index in payloads.indices {
                group.addTask { (index, try await client.download("f\(index)")) }
            }
            return try await group.reduce(into: [Int: ByteBuffer]()) { $0[$1.0] = $1.1 }
        }
        for (index, payload) in payloads.enumerated() {
            XCTAssertEqual(downloaded[index], payload)
        }
        try await client.quit()
    }

    func testPASVFallback() async throws {
        var configuration = self.configuration
        configuration.preferExtendedPassiveMode = false
        try await FTPClient.withConnection(to: configuration) { client in
            try await client.upload(ByteBuffer(string: "via PASV"), to: "p.txt")
            let value16 = try await client.download("p.txt")
            XCTAssertEqual(String(buffer: value16), "via PASV")
        }
    }

    func testConnectFailure() async {
        let port = self.server.localAddress!.port!
        try? await self.server.close().get()
        do {
            _ = try await FTPClient.connect(to: .init(host: "127.0.0.1", port: port))
            XCTFail("expected connection failure")
        } catch {
            // Expected.
        }
        // Let tearDown's close succeed.
        self.server = try? await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .bind(host: "127.0.0.1", port: 0).get()
    }
}
