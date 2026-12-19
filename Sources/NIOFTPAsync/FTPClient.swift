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
import NIOFTP
import NIOPosix
import NIOSSL

/// A high-level async/await FTP client.
///
/// ``FTPClient`` owns one control connection, logs in, and opens a passive-mode data connection
/// for each transfer. Operations are serialized: it is safe to call methods concurrently from
/// several tasks, but they run one after another, because FTP allows only one transfer at a time
/// per control connection. Open several clients for parallel transfers.
///
/// ```swift
/// try await FTPClient.withConnection(to: .init(host: "ftp.example.com")) { client in
///     for entry in try await client.list() {
///         print(entry.name)
///     }
///     let data = try await client.download("readme.txt")
/// }
/// ```
///
/// Failed commands throw ``NIOFTPError`` with type ``NIOFTPError/ErrorType/negativeReply``; the
/// server's reply is in ``NIOFTPError/reply``.
@available(macOS 10.15, iOS 13, tvOS 13, watchOS 6, *)
public final class FTPClient: Sendable {
    /// How to connect and log in.
    public struct Configuration: Sendable {
        /// The server host name or IP address.
        public var host: String
        /// The control connection port.
        public var port: Int
        /// The user name. Defaults to anonymous login.
        public var username: String
        /// The password.
        public var password: String
        /// The account, sent with `ACCT` if the server asks for one (reply `332`).
        public var account: String?
        /// The representation type set after login. `.image` (binary) is almost always what you want.
        public var transferType: FTPTransferType
        /// Try `EPSV` before `PASV`. `EPSV` is required for IPv6 and works through more NATs.
        public var preferExtendedPassiveMode: Bool
        /// Use the IP address the server sends in a `PASV` reply. By default it is ignored and the
        /// data connection goes to the same address as the control connection, which protects
        /// against servers that advertise private addresses or point the client at a third host.
        public var trustPassiveModeAddress: Bool
        /// The timeout for opening the control and data connections.
        public var connectTimeout: TimeAmount
        /// The most bytes ``FTPClient/download(_:)`` and ``FTPClient/list(_:)`` buffer in memory.
        public var maximumBufferedTransferSize: Int
        /// FTPS settings. `nil` (the default) means plain FTP, with the password sent in the clear.
        public var tls: TLS?

        public init(
            host: String,
            port: Int = 21,
            username: String = "anonymous",
            password: String = "anonymous@",
            account: String? = nil,
            transferType: FTPTransferType = .image,
            preferExtendedPassiveMode: Bool = true,
            trustPassiveModeAddress: Bool = false,
            connectTimeout: TimeAmount = .seconds(10),
            maximumBufferedTransferSize: Int = 64 * 1024 * 1024,
            tls: TLS? = nil
        ) {
            self.host = host
            self.port = port
            self.username = username
            self.password = password
            self.account = account
            self.transferType = transferType
            self.preferExtendedPassiveMode = preferExtendedPassiveMode
            self.trustPassiveModeAddress = trustPassiveModeAddress
            self.connectTimeout = connectTimeout
            self.maximumBufferedTransferSize = maximumBufferedTransferSize
            self.tls = tls
        }
    }

    /// FTP over TLS (RFC 4217).
    public struct TLS: Sendable {
        /// How TLS is started on the control connection.
        public enum Mode: Hashable, Sendable {
            /// Connect in plain text, then upgrade with `AUTH TLS` before logging in. Usually port 21.
            case explicit
            /// Start TLS as soon as the connection opens. Usually port 990.
            case implicit
        }

        /// How TLS is started.
        public var mode: Mode
        /// The TLS settings: trust roots, certificate verification, client certificate, and so on.
        public var configuration: TLSConfiguration
        /// The name used for SNI and to verify the server's certificate. If `nil`, the configured
        /// ``Configuration/host`` is used, unless it is an IP address, in which case no SNI is sent
        /// and the certificate must instead contain the server's IP address.
        public var serverHostname: String?
        /// Encrypt data connections too (`PROT P`). If `false`, only the control connection, and so
        /// the password, is protected (`PROT C`).
        public var protectDataConnections: Bool

        public init(
            mode: Mode = .explicit,
            configuration: TLSConfiguration = .makeClientConfiguration(),
            serverHostname: String? = nil,
            protectDataConnections: Bool = true
        ) {
            self.mode = mode
            self.configuration = configuration
            self.serverHostname = serverHostname
            self.protectDataConnections = protectDataConnections
        }
    }

    /// The configuration this client was created with.
    public let configuration: Configuration

    /// The server's greeting.
    public let greeting: FTPReply

    /// The underlying control channel, whose pipeline contains a ``NIOFTPClientHandler``.
    public let channel: Channel

    private let lock = AsyncSerialLock()

    /// The TLS context and host name for data connections, if they are protected.
    private let dataTLS: (context: NIOSSLContext, hostname: String?)?

    private init(
        configuration: Configuration,
        greeting: FTPReply,
        channel: Channel,
        dataTLS: (context: NIOSSLContext, hostname: String?)?
    ) {
        self.configuration = configuration
        self.greeting = greeting
        self.channel = channel
        self.dataTLS = dataTLS
    }

    // MARK: - Connection lifecycle

    /// Connect to a server and log in.
    ///
    /// The returned client must be shut down with ``quit()`` or ``close()``.
    /// Prefer ``withConnection(to:group:_:)``, which does that for you.
    public static func connect(
        to configuration: Configuration,
        group: EventLoopGroup = MultiThreadedEventLoopGroup.singleton
    ) async throws -> FTPClient {
        let tls = try configuration.tls.map { tls in
            (
                settings: tls,
                context: try NIOSSLContext(configuration: tls.configuration),
                hostname: tls.serverHostname ?? (Self.isIPAddress(configuration.host) ? nil : configuration.host)
            )
        }
        let loop = group.next()
        // A host name can resolve to several addresses, and NIO then opens a channel for each one it
        // tries. Every channel gets its own greeting, so that a failed or abandoned attempt cannot
        // complete the greeting of the channel that wins.
        let (channel, greetingFuture) = try await ClientBootstrap(group: loop)
            .connectTimeout(configuration.connectTimeout)
            .connect(host: configuration.host, port: configuration.port) { channel in
                channel.eventLoop.makeCompletedFuture {
                    if let tls, tls.settings.mode == .implicit {
                        try channel.pipeline.syncOperations.addHandler(
                            NIOSSLClientHandler(context: tls.context, serverHostname: tls.hostname)
                        )
                    }
                    // The handler always completes the promise, at the latest when it is removed.
                    let greetingPromise = channel.eventLoop.makePromise(of: FTPReply.self)
                    do {
                        try channel.pipeline.syncOperations.addHandler(
                            NIOFTPClientHandler(greetingPromise: greetingPromise)
                        )
                    } catch {
                        greetingPromise.fail(error)
                        throw error
                    }
                    return (channel, greetingPromise.futureResult)
                }
            }

        do {
            let greeting = try await greetingFuture.get()
            if let tls, tls.settings.mode == .explicit {
                try await Self.upgradeToTLS(channel: channel, context: tls.context, hostname: tls.hostname)
            }
            let protectData = tls?.settings.protectDataConnections == true
            let client = FTPClient(
                configuration: configuration,
                greeting: greeting,
                channel: channel,
                dataTLS: protectData ? tls.map { ($0.context, $0.hostname) } : nil
            )
            try await client.logIn()
            if tls != nil {
                // RFC 4217: PBSZ must precede PROT; for TLS the buffer size is always 0.
                try await client.expectCompletion(.pbsz(0))
                try await client.expectCompletion(.prot(protectData ? "P" : "C"))
            }
            return client
        } catch {
            try? await channel.close().get()
            throw error
        }
    }

    /// Connect, log in, run `body`, then send `QUIT` and close the connection, even if `body` throws.
    public static func withConnection<Result>(
        to configuration: Configuration,
        group: EventLoopGroup = MultiThreadedEventLoopGroup.singleton,
        isolation: isolated (any Actor)? = #isolation,
        _ body: (FTPClient) async throws -> sending Result
    ) async throws -> sending Result {
        let client = try await FTPClient.connect(to: configuration, group: group)
        let result: Result
        do {
            result = try await body(client)
        } catch {
            try? await client.quit()
            throw error
        }
        try await client.quit()
        return result
    }

    /// Send `QUIT`, then close the connection.
    public func quit() async throws {
        defer { self.channel.close(promise: nil) }
        _ = try await self.lock.withLock {
            try await self.channel.sendFTPCommand(.quit).get()
        }
    }

    /// Close the connection without sending `QUIT`. Outstanding operations fail.
    public func close() async throws {
        do {
            try await self.channel.close().get()
        } catch ChannelError.alreadyClosed {
            // Fine.
        }
    }

    /// Send `AUTH TLS` and, once the server agrees, start TLS on the control connection.
    private static func upgradeToTLS(channel: Channel, context: NIOSSLContext, hostname: String?) async throws {
        let reply = try await channel.sendFTPCommand(.auth("TLS")).get()
        guard reply.code == .securityExchangeComplete else {
            throw NIOFTPError.negativeReply(reply)
        }
        // Nothing else is in flight, and the server sends nothing until our ClientHello, so the TLS
        // handler can go in front of the FTP handler without racing any plaintext. Commands written
        // after this point are held by the TLS handler until the handshake completes, and a
        // handshake failure fails them through NIOFTPClientHandler.errorCaught.
        try await channel.eventLoop.submit {
            try channel.pipeline.syncOperations.addHandler(
                NIOSSLClientHandler(context: context, serverHostname: hostname),
                position: .first
            )
        }.get()
    }

    private static func isIPAddress(_ host: String) -> Bool {
        (try? SocketAddress(ipAddress: host, port: 0)) != nil
    }

    private func logIn() async throws {
        var reply = try await self.channel.sendFTPCommand(.user(self.configuration.username)).get()
        if reply.code == .userNameOKNeedPassword {
            reply = try await self.channel.sendFTPCommand(.pass(self.configuration.password)).get()
        }
        if reply.code == .needAccount, let account = self.configuration.account {
            reply = try await self.channel.sendFTPCommand(.acct(account)).get()
        }
        guard reply.code.category == .positiveCompletion else {
            throw NIOFTPError.negativeReply(reply)
        }
        try await self.channel.sendFTPCommand(.type(self.configuration.transferType)).get().requirePositive()
    }

    // MARK: - Raw commands

    /// Send any command and return the final reply, without checking it.
    ///
    /// Do not use this for commands that need a data connection; use the transfer methods instead.
    @discardableResult
    public func send(_ command: FTPCommand) async throws -> FTPReply {
        try await self.lock.withLock {
            try await self.channel.sendFTPCommand(command).get()
        }
    }

    /// Send a command and throw unless the reply is a positive completion (2xx).
    @discardableResult
    private func expectCompletion(_ command: FTPCommand) async throws -> FTPReply {
        let reply = try await self.send(command)
        guard reply.code.category == .positiveCompletion else {
            throw NIOFTPError.negativeReply(reply)
        }
        return reply
    }

    // MARK: - Directories

    /// The current working directory (`PWD`).
    public func currentDirectory() async throws -> String {
        let reply = try await self.expectCompletion(.pwd)
        guard let path = reply.pathname else {
            throw NIOFTPError.negativeReply(reply)
        }
        return path
    }

    /// Change the working directory (`CWD`).
    public func changeDirectory(_ path: String) async throws {
        try await self.expectCompletion(.cwd(path))
    }

    /// Change to the parent directory (`CDUP`).
    public func changeToParentDirectory() async throws {
        try await self.expectCompletion(.cdup)
    }

    /// Create a directory (`MKD`) and return the server's pathname for it, if it sent one.
    @discardableResult
    public func makeDirectory(_ path: String) async throws -> String? {
        try await self.expectCompletion(.mkd(path)).pathname
    }

    /// Remove an empty directory (`RMD`).
    public func removeDirectory(_ path: String) async throws {
        try await self.expectCompletion(.rmd(path))
    }

    // MARK: - Files

    /// Delete a file (`DELE`).
    public func delete(_ path: String) async throws {
        try await self.expectCompletion(.dele(path))
    }

    /// Rename a file or directory (`RNFR` + `RNTO`).
    public func rename(_ from: String, to: String) async throws {
        try await self.lock.withLock {
            let first = try await self.channel.sendFTPCommand(.rnfr(from)).get()
            guard first.code == .fileActionPendingFurtherInformation else {
                throw NIOFTPError.negativeReply(first)
            }
            let second = try await self.channel.sendFTPCommand(.rnto(to)).get()
            guard second.code.category == .positiveCompletion else {
                throw NIOFTPError.negativeReply(second)
            }
        }
    }

    /// The size of a file in bytes (`SIZE`, RFC 3659).
    ///
    /// In ASCII mode servers may report the size after line-ending conversion.
    public func size(of path: String) async throws -> UInt64 {
        let reply = try await self.expectCompletion(.size(path))
        guard let size = UInt64(reply.lines[0].trimmingCharacters(in: " ")) else {
            throw NIOFTPError.negativeReply(reply)
        }
        return size
    }

    /// The modification time of a file (`MDTM`, RFC 3659), as the raw UTC `YYYYMMDDHHMMSS[.sss]` string.
    public func modificationTime(of path: String) async throws -> String {
        try await self.expectCompletion(.mdtm(path)).lines[0].trimmingCharacters(in: " ")
    }

    /// The server's feature list (`FEAT`, RFC 2389), one feature per element, e.g. `"SIZE"`, `"REST STREAM"`.
    public func features() async throws -> [String] {
        let reply = try await self.send(.feat)
        guard reply.code == .systemStatus else { return [] }
        // The first and last lines are free text; features are the indented lines in between.
        return reply.lines.dropFirst().dropLast().map { $0.trimmingCharacters(in: " ") }.filter { !$0.isEmpty }
    }

    // MARK: - Listings

    /// List a directory with `MLSD` (RFC 3659), which returns machine-readable facts.
    ///
    /// Entries for the directory itself and its parent (`type=cdir` / `type=pdir`) are removed.
    public func list(_ path: String? = nil) async throws -> [FTPFacts] {
        let text = String(buffer: try await self.downloadBuffered(.mlsd(path)))
        return try FTPFacts.parseListing(text).filter { $0.type != "cdir" && $0.type != "pdir" }
    }

    /// List the names in a directory with `NLST`.
    public func listNames(_ path: String? = nil) async throws -> [String] {
        let text = String(buffer: try await self.downloadBuffered(.nlst(path)))
        return text.split(whereSeparator: { $0 == "\r\n" || $0 == "\n" || $0 == "\r" }).map(String.init)
    }

    /// List a directory with `LIST`, returning the server's human-readable text as is.
    public func rawList(_ path: String? = nil) async throws -> String {
        String(buffer: try await self.downloadBuffered(.list(path)))
    }

    // MARK: - Transfers

    /// Download a file into memory (`RETR`).
    ///
    /// Throws ``NIOFTPError/ErrorType/dataTooLarge`` if the file exceeds
    /// ``Configuration/maximumBufferedTransferSize``. Use ``download(_:offset:chunkHandler:)`` for large files.
    public func download(_ path: String) async throws -> ByteBuffer {
        try await self.downloadBuffered(.retr(path))
    }

    /// Download a file, passing each chunk to `chunkHandler` as it arrives (`RETR`).
    ///
    /// Backpressure is applied: the next chunk is not read from the network until `chunkHandler` returns.
    ///
    /// - parameters:
    ///     - offset: Resume from this byte offset with `REST` (RFC 3659). The server must support it.
    public func download(
        _ path: String,
        offset: UInt64 = 0,
        isolation: isolated (any Actor)? = #isolation,
        chunkHandler: (ByteBuffer) async throws -> Void
    ) async throws {
        try await self.transfer(.retr(path), restartAt: offset) { inbound, _ in
            for try await chunk in inbound {
                try await chunkHandler(chunk)
            }
        }
    }

    /// Upload bytes to a file (`STOR`, or `APPE` if `append` is true).
    public func upload(_ data: ByteBuffer, to path: String, append: Bool = false) async throws {
        try await self.upload(to: path, append: append) { writer in
            try await writer.write(data)
        }
    }

    /// Upload a file whose contents are produced by `body` (`STOR`, or `APPE` if `append` is true).
    ///
    /// Write chunks with the given writer; the upload ends when `body` returns. Backpressure is applied.
    public func upload(
        to path: String,
        append: Bool = false,
        isolation: isolated (any Actor)? = #isolation,
        _ body: (NIOAsyncChannelOutboundWriter<ByteBuffer>) async throws -> Void
    ) async throws {
        try await self.transfer(append ? .appe(path) : .stor(path), restartAt: 0) { _, outbound in
            try await body(outbound)
        }
    }

    private func downloadBuffered(_ command: FTPCommand) async throws -> ByteBuffer {
        let limit = self.configuration.maximumBufferedTransferSize
        return try await self.transfer(command, restartAt: 0) { inbound, _ in
            var result = ByteBuffer()
            for try await var chunk in inbound {
                guard result.readableBytes + chunk.readableBytes <= limit else {
                    throw NIOFTPError.dataTooLarge(limit: limit)
                }
                result.writeBuffer(&chunk)
            }
            return result
        }
    }

    /// Run one command that uses a passive-mode data connection.
    ///
    /// 1. Open the data connection (EPSV/PASV, then connect).
    /// 2. Send `REST` if resuming, then the transfer command.
    /// 3. Wait for the `150`/`125` preliminary reply (a negative final reply here means the
    ///    server refused, and the data connection is closed unused).
    /// 4. Run `body` against the data connection, then half-close it so the server sees the end of an upload.
    /// 5. Wait for the final `226` reply, then close the data connection.
    private func transfer<Result>(
        _ command: FTPCommand,
        restartAt offset: UInt64,
        isolation: isolated (any Actor)? = #isolation,
        _ body: (NIOAsyncChannelInboundStream<ByteBuffer>, NIOAsyncChannelOutboundWriter<ByteBuffer>) async throws
            -> sending Result
    ) async throws -> sending Result {
        try await self.lock.withLock {
            let data = try await self.openDataConnection()

            // From here on the data channel is ours to clean up. Everything that can fail happens inside
            // executeThenClose, which finishes the writer before closing on every path. Closing only the
            // channel is not enough: NIOAsyncWriter traps if it is released before finish() is called.
            return try await data.executeThenClose { inbound, outbound in
                // Why the command failed, if it has. See below.
                let commandFailure = NIOLockedValueBox<(any Error)?>(nil)
                do {
                    try Task.checkCancellation()

                    if offset > 0 {
                        let rest = try await self.channel.sendFTPCommand(.rest(offset)).get()
                        guard rest.code == .fileActionPendingFurtherInformation else {
                            throw NIOFTPError.negativeReply(rest)
                        }
                        // Do not stop between REST and the transfer command: the server would apply the
                        // offset to the next transfer.
                    }

                    // Succeeded by the first preliminary reply, or by a positive final reply if the server
                    // skips the preliminary one. Failed by a negative final reply.
                    let startedPromise = self.channel.eventLoop.makePromise(of: FTPReply.self)
                    let finalReply = self.channel.sendFTPCommand(command) { startedPromise.succeed($0) }
                    finalReply.whenComplete { result in
                        switch result {
                        case .success(let reply) where reply.isPositive:
                            startedPromise.succeed(reply)
                            return
                        case .success(let reply):
                            commandFailure.withLockedValue { $0 = NIOFTPError.negativeReply(reply) }
                        case .failure(let error):
                            commandFailure.withLockedValue { $0 = error }
                        }
                        startedPromise.fail(commandFailure.withLockedValue { $0! })
                        // If `body` is already running, the server may never close the data connection
                        // itself (the control connection may be gone), so unblock it.
                        Self.abort(data.channel)
                    }
                    _ = try await startedPromise.futureResult.get()

                    let result = try await body(inbound, outbound)
                    // Cancellation ends the inbound stream as if the transfer were complete. Without this
                    // check a cancelled download would wait for a final reply that cannot come, because the
                    // server is blocked sending data nobody reads.
                    try Task.checkCancellation()
                    // Half-close: the shutdown is sent once pending writes are flushed, which marks the end
                    // of an upload. Closing fully here instead would discard unsent data.
                    outbound.finish()
                    // Keep the connection open until the server confirms it has received everything.
                    let reply = try await finalReply.get()
                    guard reply.code.category == .positiveCompletion else {
                        throw NIOFTPError.negativeReply(reply)
                    }
                    return result
                } catch {
                    Self.abort(data.channel)
                    // Prefer the server's reason to its side effects, such as a write to a closed channel.
                    throw commandFailure.withLockedValue { $0 } ?? error
                }
            }
        }
    }

    /// Close a data channel at once, without the TLS closing handshake.
    ///
    /// After a failure the peer may not answer `close_notify`, and waiting for it would hold up the
    /// session until NIOSSL's shutdown timeout. Skipping it also lets a TLS server tell an abandoned
    /// upload from a complete one.
    private static func abort(_ channel: Channel) {
        channel.eventLoop.execute {
            if let tls = try? channel.pipeline.syncOperations.context(handlerType: NIOSSLClientHandler.self) {
                // Closing from the TLS handler's context starts at the handler before it.
                tls.close(promise: nil)
            } else {
                channel.close(promise: nil)
            }
        }
    }

    private func openDataConnection() async throws -> NIOAsyncChannel<ByteBuffer, ByteBuffer> {
        let controlHost = self.channel.remoteAddress?.ipAddress ?? self.configuration.host
        var target: FTPHostPort?

        if self.configuration.preferExtendedPassiveMode {
            let reply = try await self.channel.sendFTPCommand(.epsv).get()
            if reply.code == .enteringExtendedPassiveMode {
                target = FTPHostPort(host: controlHost, port: try FTPHostPort(extendedPassiveReply: reply).port)
            }
        }
        if target == nil {
            let reply = try await self.channel.sendFTPCommand(.pasv).get()
            guard reply.code == .enteringPassiveMode else {
                throw NIOFTPError.negativeReply(reply)
            }
            var hostPort = try FTPHostPort(passiveReply: reply)
            if !self.configuration.trustPassiveModeAddress {
                hostPort.host = controlHost
            }
            target = hostPort
        }

        return try await ClientBootstrap(group: self.channel.eventLoop)
            .connectTimeout(self.configuration.connectTimeout)
            .connect(host: target!.host, port: target!.port) { [dataTLS = self.dataTLS] channel in
                channel.eventLoop.makeCompletedFuture {
                    if let dataTLS {
                        try channel.pipeline.syncOperations.addHandler(
                            NIOSSLClientHandler(context: dataTLS.context, serverHostname: dataTLS.hostname)
                        )
                    }
                    return try NIOAsyncChannel<ByteBuffer, ByteBuffer>(
                        wrappingChannelSynchronously: channel,
                        configuration: .init(isOutboundHalfClosureEnabled: true)
                    )
                }
            }
    }
}

extension String {
    fileprivate func trimmingCharacters(in character: Character) -> String {
        String(self.drop(while: { $0 == character }).reversed().drop(while: { $0 == character }).reversed())
    }
}
