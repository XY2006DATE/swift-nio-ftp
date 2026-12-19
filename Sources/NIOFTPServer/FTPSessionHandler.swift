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
import NIOPosix
import NIOSSL

/// An accepted passive-mode data connection and the bytes the client sends on it.
struct DataConnection: Sendable {
    var channel: Channel
    var received: EventLoopFuture<ByteBuffer>
}

/// Hands out a data connection once it is active. Only the first connection to a listener is
/// used: a promise ignores later completions.
final class DataConnectionActivator: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer

    private let promise: EventLoopPromise<DataConnection>
    private let received: EventLoopFuture<ByteBuffer>

    init(promise: EventLoopPromise<DataConnection>, received: EventLoopFuture<ByteBuffer>) {
        self.promise = promise
        self.received = received
    }

    func channelActive(context: ChannelHandlerContext) {
        self.promise.succeed(DataConnection(channel: context.channel, received: self.received))
        context.fireChannelActive()
    }
}

/// Handles one FTP control connection: login, navigation and passive-mode transfers.
final class FTPSessionHandler: ChannelInboundHandler {
    typealias InboundIn = FTPCommand
    typealias OutboundOut = FTPReply

    private let root: URL
    private var cwd = "/"
    private var user: String?
    private var loggedIn = false
    private var renameFrom: String?
    private var transferType: FTPTransferType = .ascii

    /// The TLS context, if this server offers FTPS.
    private let tls: NIOSSLContext?
    /// Whether the control connection is encrypted (after `AUTH TLS`, or from the start for implicit FTPS).
    private var controlProtected: Bool
    private var receivedPBSZ = false
    /// Whether data connections are encrypted (`PROT P`).
    private var protectData = false

    /// The listener for the next data connection, set by PASV/EPSV.
    private var passive: (listener: Channel, connection: EventLoopPromise<DataConnection>)?

    /// - parameters:
    ///     - tls: Offer FTPS with this context.
    ///     - implicitTLS: The pipeline already starts with a TLS handler (implicit FTPS).
    init(root: URL, tls: NIOSSLContext? = nil, implicitTLS: Bool = false) {
        self.root = root
        self.tls = tls
        self.controlProtected = implicitTLS
        // Implicit FTPS protects data connections by default.
        self.protectData = implicitTLS
    }

    func channelActive(context: ChannelHandlerContext) {
        self.reply(context, .serviceReady, "NIOFTP example server ready.")
        context.fireChannelActive()
    }

    func channelInactive(context: ChannelHandlerContext) {
        self.closePassiveListener()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if let error = error as? NIOFTPError, error.type == .invalidCommand {
            self.reply(context, .syntaxErrorInParameters, "Syntax error in parameters or arguments.")
        } else {
            context.close(promise: nil)
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let command = self.unwrapInboundIn(data)

        switch command {
        case .user, .pass, .quit, .syst, .feat, .noop, .help, .opts, .auth, .pbsz, .prot:
            ()
        default:
            guard self.loggedIn else {
                self.reply(context, .notLoggedIn, "Please log in with USER and PASS.")
                return
            }
        }

        // RNFR must be immediately followed by RNTO.
        if case .rnfr(let path) = command {
            return self.handleRenameFrom(path, context: context)
        }
        if case .rnto = command {} else {
            self.renameFrom = nil
        }

        switch command {
        case .auth(let mechanism):
            guard let tls = self.tls, ["TLS", "TLS-C", "SSL"].contains(mechanism.uppercased()) else {
                return self.reply(context, .commandNotImplementedForParameter, "AUTH \(mechanism) not supported.")
            }
            guard !self.controlProtected else {
                return self.reply(context, .badSequenceOfCommands, "Already using TLS.")
            }
            self.reply(context, .securityExchangeComplete, "AUTH TLS successful.")
            // Insert TLS in the same event loop tick as the 234 reply: the reply has already been
            // passed to the socket in plain text, and the client's ClientHello cannot be read before this.
            do {
                try context.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: tls), position: .first)
                self.controlProtected = true
                // RFC 4217: a security exchange resets the login state.
                self.loggedIn = false
                self.user = nil
            } catch {
                context.close(promise: nil)
            }
        case .pbsz:
            guard self.controlProtected else {
                return self.reply(context, .badSequenceOfCommands, "PBSZ requires a TLS connection.")
            }
            self.receivedPBSZ = true
            self.reply(context, .commandOK, "PBSZ=0")
        case .prot(let level):
            guard self.controlProtected, self.receivedPBSZ else {
                return self.reply(context, .badSequenceOfCommands, "PBSZ is required first.")
            }
            switch level.uppercased() {
            case "P":
                self.protectData = true
                self.reply(context, .commandOK, "Data connections will be encrypted.")
            case "C":
                self.protectData = false
                self.reply(context, .commandOK, "Data connections will be in clear text.")
            default:
                self.reply(context, .commandNotImplementedForParameter, "PROT \(level) not supported.")
            }
        case .user(let name):
            self.user = name
            self.loggedIn = false
            self.reply(context, .userNameOKNeedPassword, "Password required for \(name).")
        case .pass:
            guard self.user != nil else {
                return self.reply(context, .badSequenceOfCommands, "Login with USER first.")
            }
            // This example accepts any password.
            self.loggedIn = true
            self.reply(context, .userLoggedIn, "User logged in.")
        case .quit:
            context.writeAndFlush(self.wrapOutboundOut(FTPReply(code: .serviceClosingControlConnection, "Goodbye.")))
                .assumeIsolated()
                .whenComplete { _ in context.close(promise: nil) }
        case .syst:
            self.reply(context, .systemType, "UNIX Type: L8")
        case .feat:
            self.reply(
                context,
                FTPReply(
                    code: .systemStatus,
                    lines: ["Features:"] + (self.tls == nil ? [] : [" AUTH TLS", " PBSZ", " PROT"])
                        + [" EPSV", " MDTM", " MLSD", " SIZE", " UTF8", "End"]
                )
            )
        case .opts(let option) where option.uppercased().hasPrefix("UTF8"):
            self.reply(context, .commandOK, "UTF8 mode is always on.")
        case .noop:
            self.reply(context, .commandOK, "NOOP ok.")
        case .help:
            self.reply(context, .helpMessage, "See RFC 959.")
        case .type(let type):
            switch type {
            case .ascii, .image:
                self.transferType = type
                self.reply(context, .commandOK, "Type set to \(type == .ascii ? "A" : "I").")
            default:
                self.reply(context, .commandNotImplementedForParameter, "Unsupported type.")
            }
        case .mode(let mode):
            mode.uppercased() == "S"
                ? self.reply(context, .commandOK, "Mode set to S.")
                : self.reply(context, .commandNotImplementedForParameter, "Only stream mode is supported.")
        case .stru(let structure):
            structure.uppercased() == "F"
                ? self.reply(context, .commandOK, "Structure set to F.")
                : self.reply(context, .commandNotImplementedForParameter, "Only file structure is supported.")
        case .pwd:
            let quoted = self.cwd.replacingOccurrences(of: "\"", with: "\"\"")
            self.reply(context, .pathnameCreated, "\"\(quoted)\" is the current directory.")
        case .cwd(let path):
            self.changeDirectory(to: path, context: context)
        case .cdup:
            self.changeDirectory(to: "..", context: context)
        case .pasv:
            self.enterPassiveMode(extended: false, context: context)
        case .epsv:
            self.enterPassiveMode(extended: true, context: context)
        case .port, .eprt:
            self.reply(context, .commandNotImplemented, "Active mode is not supported; use PASV or EPSV.")
        case .list(let path), .nlst(let path), .mlsd(let path):
            self.sendListing(command, path: path, context: context)
        case .retr(let path):
            self.retrieve(path, context: context)
        case .stor(let path):
            self.store(path, append: false, context: context)
        case .appe(let path):
            self.store(path, append: true, context: context)
        case .size(let path):
            let url = self.fileURL(path)
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                attributes[.type] as? FileAttributeType == .typeRegular,
                let size = attributes[.size] as? NSNumber
            else {
                return self.reply(context, .fileUnavailable, "Could not get file size.")
            }
            self.reply(context, .fileStatus, "\(size)")
        case .mdtm(let path):
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: self.fileURL(path).path),
                let date = attributes[.modificationDate] as? Date
            else {
                return self.reply(context, .fileUnavailable, "Could not get modification time.")
            }
            self.reply(context, .fileStatus, Self.timestamp(date))
        case .dele(let path):
            self.fileOperation(context, success: .fileActionOK, "File deleted.") {
                var isDirectory: ObjCBool = false
                let url = self.fileURL(path)
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue
                else { throw CocoaError(.fileNoSuchFile) }
                try FileManager.default.removeItem(at: url)
            }
        case .mkd(let path):
            let virtual = self.resolve(path)
            let quoted = virtual.replacingOccurrences(of: "\"", with: "\"\"")
            self.fileOperation(context, success: .pathnameCreated, "\"\(quoted)\" created.") {
                try FileManager.default.createDirectory(at: self.url(forVirtual: virtual), withIntermediateDirectories: false)
            }
        case .rmd(let path):
            self.fileOperation(context, success: .fileActionOK, "Directory removed.") {
                let url = self.fileURL(path)
                guard self.resolve(path) != "/", try FileManager.default.contentsOfDirectory(atPath: url.path).isEmpty
                else { throw CocoaError(.fileWriteNoPermission) }
                try FileManager.default.removeItem(at: url)
            }
        case .rnto(let path):
            guard let from = self.renameFrom else {
                return self.reply(context, .badSequenceOfCommands, "RNFR required first.")
            }
            self.renameFrom = nil
            self.fileOperation(context, success: .fileActionOK, "Rename successful.") {
                try FileManager.default.moveItem(at: self.url(forVirtual: from), to: self.fileURL(path))
            }
        case .abor:
            self.closePassiveListener()
            self.reply(context, .closingDataConnection, "No transfer to abort.")
        default:
            self.reply(context, .commandNotImplemented, "\(command.verb) not implemented.")
        }
    }

    // MARK: - Commands

    private func handleRenameFrom(_ path: String, context: ChannelHandlerContext) {
        let virtual = self.resolve(path)
        guard FileManager.default.fileExists(atPath: self.url(forVirtual: virtual).path) else {
            return self.reply(context, .fileUnavailable, "File not found.")
        }
        self.renameFrom = virtual
        self.reply(context, .fileActionPendingFurtherInformation, "Ready for RNTO.")
    }

    private func changeDirectory(to path: String, context: ChannelHandlerContext) {
        let virtual = self.resolve(path)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: self.url(forVirtual: virtual).path, isDirectory: &isDirectory),
            isDirectory.boolValue
        else {
            return self.reply(context, .fileUnavailable, "No such directory.")
        }
        self.cwd = virtual
        self.reply(context, .fileActionOK, "Directory changed to \(virtual).")
    }

    private func closePassiveListener() {
        self.passive?.listener.close(promise: nil)
        self.passive?.connection.fail(ChannelError.ioOnClosedChannel)
        self.passive = nil
    }

    private func enterPassiveMode(extended: Bool, context: ChannelHandlerContext) {
        self.closePassiveListener()

        guard let localIP = context.channel.localAddress?.ipAddress else {
            return self.reply(context, .cannotOpenDataConnection, "Cannot determine local address.")
        }
        if !extended && localIP.contains(":") {
            return self.reply(context, .commandNotImplementedForParameter, "PASV is IPv4 only; use EPSV.")
        }

        let connectionPromise = context.eventLoop.makePromise(of: DataConnection.self)
        let dataTLS = self.protectData ? self.tls : nil
        ServerBootstrap(group: context.eventLoop)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let received = channel.eventLoop.makePromise(of: ByteBuffer.self)
                    if let dataTLS {
                        try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: dataTLS))
                    }
                    try channel.pipeline.syncOperations.addHandlers([
                        DataConnectionActivator(promise: connectionPromise, received: received.futureResult),
                        FTPDataCollector(promise: received),
                    ])
                }
            }
            .bind(host: localIP, port: 0)
            .assumeIsolated()
            .whenComplete { result in
                switch result {
                case .success(let listener):
                    let port = listener.localAddress!.port!
                    self.passive = (listener, connectionPromise)
                    let reply =
                        extended
                        ? FTPReply.enteringExtendedPassiveMode(port: port)
                        : FTPReply.enteringPassiveMode(FTPHostPort(host: localIP, port: port))
                    self.reply(context, reply)
                    // Stop listening once the client connects.
                    connectionPromise.futureResult.whenComplete { _ in listener.close(promise: nil) }
                case .failure:
                    connectionPromise.fail(ChannelError.ioOnClosedChannel)
                    self.reply(context, .cannotOpenDataConnection, "Cannot open passive listener.")
                }
            }
    }

    private func sendListing(_ command: FTPCommand, path: String?, context: ChannelHandlerContext) {
        // Many clients send "LIST -la"; ignore option-like arguments.
        let target = path.flatMap { $0.hasPrefix("-") ? nil : $0 } ?? "."
        let url = self.fileURL(target)
        let names: [String]
        do {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
                throw CocoaError(.fileNoSuchFile)
            }
            names = isDirectory.boolValue
                ? try FileManager.default.contentsOfDirectory(atPath: url.path).sorted()
                : [url.lastPathComponent]
        } catch {
            return self.reply(context, .fileUnavailable, "Cannot list \(target).")
        }
        let directory = names.count == 1 && names[0] == url.lastPathComponent && !Self.isDirectory(url)
            ? url.deletingLastPathComponent() : url

        var lines: [String] = []
        for name in names {
            let entry = directory.appendingPathComponent(name)
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: entry.path) else { continue }
            switch command {
            case .nlst: lines.append(name)
            case .mlsd: lines.append(Self.mlsxLine(name: name, attributes: attributes))
            default: lines.append(Self.listLine(name: name, attributes: attributes))
            }
        }
        var buffer = context.channel.allocator.buffer(capacity: 256)
        for line in lines {
            buffer.writeString(line + "\r\n")
        }
        self.sendOverDataConnection(buffer, context: context)
    }

    private func retrieve(_ path: String, context: ChannelHandlerContext) {
        let url = self.fileURL(path)
        guard !Self.isDirectory(url), let data = FileManager.default.contents(atPath: url.path) else {
            return self.reply(context, .fileUnavailable, "File not found.")
        }
        var buffer = context.channel.allocator.buffer(capacity: data.count)
        buffer.writeBytes(data)
        self.sendOverDataConnection(buffer, context: context)
    }

    private func store(_ path: String, append: Bool, context: ChannelHandlerContext) {
        let url = self.fileURL(path)
        guard !Self.isDirectory(url) else {
            return self.reply(context, .fileNameNotAllowed, "Is a directory.")
        }
        self.withDataConnection(context: context) { connection in
            connection.received.assumeIsolated().whenComplete { result in
                switch result {
                case .success(var buffer):
                    let bytes = buffer.readBytes(length: buffer.readableBytes) ?? []
                    do {
                        if append, let handle = try? FileHandle(forWritingTo: url) {
                            defer { try? handle.close() }
                            try handle.seekToEnd()
                            try handle.write(contentsOf: Data(bytes))
                        } else {
                            try Data(bytes).write(to: url)
                        }
                        self.reply(context, .closingDataConnection, "Transfer complete.")
                    } catch {
                        self.reply(context, .actionAbortedLocalError, "Cannot write file.")
                    }
                case .failure:
                    self.reply(context, .connectionClosedTransferAborted, "Transfer aborted.")
                }
            }
        }
    }

    private func sendOverDataConnection(_ buffer: ByteBuffer, context: ChannelHandlerContext) {
        self.withDataConnection(context: context) { connection in
            connection.channel.writeAndFlush(buffer)
                .flatMap { connection.channel.close() }
                .hop(to: context.eventLoop)
                .assumeIsolated()
                .whenComplete { result in
                    switch result {
                    case .success:
                        self.reply(context, .closingDataConnection, "Transfer complete.")
                    case .failure:
                        self.reply(context, .connectionClosedTransferAborted, "Transfer aborted.")
                    }
                }
        }
    }

    /// Wait for the client to connect to the passive listener, send `150`, then run `body`.
    private func withDataConnection(context: ChannelHandlerContext, _ body: @escaping (DataConnection) -> Void) {
        guard let passive = self.passive else {
            return self.reply(context, .cannotOpenDataConnection, "Use PASV or EPSV first.")
        }
        self.passive = nil
        // Give the client 30 seconds to connect.
        let timeout = context.eventLoop.scheduleTask(in: .seconds(30)) {
            passive.listener.close(promise: nil)
            passive.connection.fail(ChannelError.connectTimeout(.seconds(30)))
        }
        passive.connection.futureResult
            .hop(to: context.eventLoop)
            .assumeIsolated()
            .whenComplete { result in
                timeout.cancel()
                switch result {
                case .success(let connection):
                    self.reply(context, .fileStatusOK, "Opening data connection.")
                    body(connection)
                case .failure:
                    self.reply(context, .cannotOpenDataConnection, "Cannot open data connection.")
                }
            }
    }

    private func fileOperation(
        _ context: ChannelHandlerContext,
        success code: FTPReplyCode,
        _ text: String,
        _ body: () throws -> Void
    ) {
        do {
            try body()
            self.reply(context, code, text)
        } catch {
            self.reply(context, .fileUnavailable, "Requested action not taken.")
        }
    }

    // MARK: - Paths

    /// Resolve a client path to a normalized absolute virtual path. ".." cannot climb above "/".
    private func resolve(_ path: String) -> String {
        let joined = path.hasPrefix("/") ? path : self.cwd + "/" + path
        var parts: [Substring] = []
        for component in joined.split(separator: "/") {
            switch component {
            case "", ".": continue
            case "..": _ = parts.popLast()
            default: parts.append(component)
            }
        }
        return "/" + parts.joined(separator: "/")
    }

    private func url(forVirtual virtual: String) -> URL {
        virtual == "/" ? self.root : self.root.appendingPathComponent(String(virtual.dropFirst()))
    }

    private func fileURL(_ path: String) -> URL {
        self.url(forVirtual: self.resolve(path))
    }

    // MARK: - Replies

    private func reply(_ context: ChannelHandlerContext, _ code: FTPReplyCode, _ text: String) {
        self.reply(context, FTPReply(code: code, text))
    }

    private func reply(_ context: ChannelHandlerContext, _ reply: FTPReply) {
        context.writeAndFlush(self.wrapOutboundOut(reply), promise: nil)
    }

    // MARK: - Listing formats

    private static func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMddHHmmss"
        return formatter.string(from: date)
    }

    private static func mlsxLine(name: String, attributes: [FileAttributeKey: Any]) -> String {
        let isDirectory = attributes[.type] as? FileAttributeType == .typeDirectory
        var facts = "type=\(isDirectory ? "dir" : "file");"
        if !isDirectory, let size = attributes[.size] as? NSNumber {
            facts += "size=\(size);"
        }
        if let date = attributes[.modificationDate] as? Date {
            facts += "modify=\(Self.timestamp(date));"
        }
        return "\(facts) \(name)"
    }

    private static func listLine(name: String, attributes: [FileAttributeKey: Any]) -> String {
        let isDirectory = attributes[.type] as? FileAttributeType == .typeDirectory
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "MMM dd HH:mm"
        let date = (attributes[.modificationDate] as? Date).map(formatter.string(from:)) ?? "Jan 01 00:00"
        let permissions = isDirectory ? "drwxr-xr-x" : "-rw-r--r--"
        return "\(permissions) 1 ftp ftp \(String(size).leftPadded(to: 12)) \(date) \(name)"
    }
}

extension String {
    fileprivate func leftPadded(to width: Int) -> String {
        self.count >= width ? self : String(repeating: " ", count: width - self.count) + self
    }
}
