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

/// A test-only certificate authority and a server certificate it issued for `localhost` only
/// (no IP address, so that connecting to 127.0.0.1 can test hostname checks). Generated with openssl for these tests; never use them for anything else.
enum TestCertificates {
    static let caPEM = """
-----BEGIN CERTIFICATE-----
MIIBmTCCAT+gAwIBAgIUDb0bS7s/Cv0o2Ms95li+PbqUuNAwCgYIKoZIzj0EAwIw
GTEXMBUGA1UEAwwOTklPRlRQIFRlc3QgQ0EwIBcNMjYxMjE5MDk0OTE1WhgPMjEy
NjExMjUwOTQ5MTVaMBkxFzAVBgNVBAMMDk5JT0ZUUCBUZXN0IENBMFkwEwYHKoZI
zj0CAQYIKoZIzj0DAQcDQgAE0dsIS0ThsoqyHQ0D8B/3NJ2kH3fG44jH99q+XZYi
Ct/jxHyZk0+qDMxEZ8adiyGwZ9y/fgCK9+VcMSftSFkNJqNjMGEwHQYDVR0OBBYE
FK9hSOoYJTOF8b6lw/MpkInqSKiqMB8GA1UdIwQYMBaAFK9hSOoYJTOF8b6lw/Mp
kInqSKiqMA8GA1UdEwEB/wQFMAMBAf8wDgYDVR0PAQH/BAQDAgIEMAoGCCqGSM49
BAMCA0gAMEUCIAmMqCRXuP60f/2cMaDRBMPuR4vzPUgU1S7EL9iz8qQ8AiEA+Euy
2A3ASWoC/9PkFu5AW3NaNARdjpSF5tv2o2PLETw=
-----END CERTIFICATE-----
"""

    static let serverCertificatePEM = """
-----BEGIN CERTIFICATE-----
MIIBujCCAWGgAwIBAgIUd8fb5l/xspeFUeC/xciY1LBSHzgwCgYIKoZIzj0EAwIw
GTEXMBUGA1UEAwwOTklPRlRQIFRlc3QgQ0EwIBcNMjYxMjE5MDk1MDA1WhgPMjEy
NjExMjUwOTUwMDVaMBQxEjAQBgNVBAMMCWxvY2FsaG9zdDBZMBMGByqGSM49AgEG
CCqGSM49AwEHA0IABE4CJAfh1zEO2cbTqX+NoAybzdzy/ti7RZfziYlg5LoNuBPp
4CjA6ZvPvI0Gs49MP0Aq70d5S89B+XmevtaaH4ujgYkwgYYwCQYDVR0TBAIwADAO
BgNVHQ8BAf8EBAMCB4AwEwYDVR0lBAwwCgYIKwYBBQUHAwEwFAYDVR0RBA0wC4IJ
bG9jYWxob3N0MB0GA1UdDgQWBBST6uQViB7nQ7J0SfD860HpJIqp6jAfBgNVHSME
GDAWgBSvYUjqGCUzhfG+pcPzKZCJ6kioqjAKBggqhkjOPQQDAgNHADBEAiADXU1p
fguHwdqSoQxQ4o8N+WUPvEaTzpNW8ebZ2dtQMwIgJOwv6q+e1iNFC+61NeK0gLPJ
rIA+qKjCnxkqXqmbyEE=
-----END CERTIFICATE-----
"""

    static let serverKeyPEM = """
-----BEGIN PRIVATE KEY-----
MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgz6bYz4CelXRps2aa
gMMS9I5eqte9i8UxmqkCoAqHBMWhRANCAAROAiQH4dcxDtnG06l/jaAMm83c8v7Y
u0WX84mJYOS6DbgT6eAowOmbz7yNBrOPTD9AKu9HeUvPQfl5nr7Wmh+L
-----END PRIVATE KEY-----
"""

    static func serverContext() throws -> NIOSSLContext {
        try NIOSSLContext(
            configuration: .makeServerConfiguration(
                certificateChain: [.certificate(try NIOSSLCertificate(bytes: Array(serverCertificatePEM.utf8), format: .pem))],
                privateKey: .privateKey(try NIOSSLPrivateKey(bytes: Array(serverKeyPEM.utf8), format: .pem))
            )
        )
    }

    /// A client configuration that trusts only the test CA.
    static func clientConfiguration() throws -> TLSConfiguration {
        var configuration = TLSConfiguration.makeClientConfiguration()
        configuration.trustRoots = .certificates([try NIOSSLCertificate(bytes: Array(caPEM.utf8), format: .pem)])
        return configuration
    }
}

/// End-to-end tests of FTPS (RFC 4217) between ``FTPClient`` and the example server.
final class FTPSTests: XCTestCase {
    private var root: URL!
    private var servers: [Channel] = []

    override func setUp() async throws {
        self.root = FileManager.default.temporaryDirectory
            .appendingPathComponent("NIOFTPSTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for server in self.servers {
            try? await server.close().get()
        }
        self.servers = []
        try FileManager.default.removeItem(at: self.root)
    }

    /// Start the example server and return its port.
    private func startServer(tls: Bool, implicit: Bool = false) async throws -> Int {
        let root = self.root!
        let context = tls ? try TestCertificates.serverContext() : nil
        let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    if implicit, let context {
                        try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: context))
                    }
                    try channel.pipeline.syncOperations.addHandlers([
                        NIOFTPServerCodec(),
                        FTPSessionHandler(root: root, tls: context, implicitTLS: implicit),
                    ])
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        self.servers.append(server)
        return server.localAddress!.port!
    }

    private func configuration(
        port: Int,
        mode: FTPClient.TLS.Mode = .explicit,
        serverHostname: String? = "localhost",
        protectData: Bool = true
    ) throws -> FTPClient.Configuration {
        FTPClient.Configuration(
            host: "127.0.0.1",
            port: port,
            connectTimeout: .seconds(5),
            tls: FTPClient.TLS(
                mode: mode,
                configuration: try TestCertificates.clientConfiguration(),
                serverHostname: serverHostname,
                protectDataConnections: protectData
            )
        )
    }

    private func roundTrip(_ configuration: FTPClient.Configuration) async throws {
        let payload = ByteBuffer(bytes: (0..<(1024 * 1024 + 3)).map { _ in UInt8.random(in: 0...255) })
        try await FTPClient.withConnection(to: configuration) { client in
            try await client.upload(payload, to: "secret.bin")
            let downloaded = try await client.download("secret.bin")
            XCTAssertEqual(downloaded, payload)
            let names = try await client.list().map(\.name)
            XCTAssertEqual(names, ["secret.bin"])
        }
        let onDisk = try Data(contentsOf: self.root.appendingPathComponent("secret.bin"))
        XCTAssertEqual(onDisk, Data(payload.readableBytesView))
    }

    func testExplicitFTPS() async throws {
        let port = try await self.startServer(tls: true)
        try await self.roundTrip(try self.configuration(port: port))
    }

    func testImplicitFTPS() async throws {
        let port = try await self.startServer(tls: true, implicit: true)
        try await self.roundTrip(try self.configuration(port: port, mode: .implicit))
    }

    func testClearDataChannel() async throws {
        let port = try await self.startServer(tls: true)
        try await self.roundTrip(try self.configuration(port: port, protectData: false))
    }

    func testIPAddressMustBeInCertificateWhenNoHostnameIsGiven() async throws {
        // The test certificate names only "localhost", so connecting by IP without a hostname fails.
        let port = try await self.startServer(tls: true)
        do {
            _ = try await FTPClient.connect(to: try self.configuration(port: port, serverHostname: nil))
            XCTFail("expected certificate verification to fail")
        } catch {
            XCTAssertTrue("\(error)".contains("failedToValidateHostname"), "\(error)")
        }
    }

    func testHostnameMismatchIsRejected() async throws {
        let port = try await self.startServer(tls: true)
        let configuration = try self.configuration(port: port, serverHostname: "wrong.example.com")
        do {
            _ = try await FTPClient.connect(to: configuration)
            XCTFail("expected certificate verification to fail")
        } catch {
            XCTAssertTrue(error is NIOSSLError || "\(error)".contains("SSL"), "\(error)")
        }
    }

    func testUntrustedCertificateIsRejected() async throws {
        let port = try await self.startServer(tls: true, implicit: true)
        var configuration = try self.configuration(port: port, mode: .implicit)
        configuration.tls!.configuration = .makeClientConfiguration()
        do {
            _ = try await FTPClient.connect(to: configuration)
            XCTFail("expected certificate verification to fail")
        } catch {
            XCTAssertTrue(error is NIOSSLError || "\(error)".contains("SSL"), "\(error)")
        }
    }

    func testServerWithoutTLSRefusesAUTH() async throws {
        let port = try await self.startServer(tls: false)
        do {
            _ = try await FTPClient.connect(to: try self.configuration(port: port))
            XCTFail("expected AUTH TLS to be refused")
        } catch let error as NIOFTPError {
            XCTAssertEqual(error.type, .negativeReply)
            XCTAssertEqual(error.reply?.code, .commandNotImplementedForParameter)
        }
    }
}
