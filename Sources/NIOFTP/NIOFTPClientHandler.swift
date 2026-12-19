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

import NIOCore

/// A command to be sent by ``NIOFTPClientHandler``, with the promise that receives its final reply.
///
/// Write values of this type into a channel whose pipeline contains a ``NIOFTPClientHandler``.
/// ``Channel/sendFTPCommand(_:preliminaryReplyHandler:)`` does this for you.
public struct FTPClientRequest: Sendable {
    /// The command to send.
    public var command: FTPCommand

    /// Completed with the final (2xx–5xx) reply to the command. Negative replies succeed the
    /// promise: they are protocol-level answers, not errors. Use ``FTPReply/requirePositive()``
    /// to turn them into errors.
    public var replyPromise: EventLoopPromise<FTPReply>?

    /// Called on the event loop with each preliminary (1xx) reply, such as `150 Opening data connection`.
    public var preliminaryReplyHandler: (@Sendable (FTPReply) -> Void)?

    public init(
        command: FTPCommand,
        replyPromise: EventLoopPromise<FTPReply>?,
        preliminaryReplyHandler: (@Sendable (FTPReply) -> Void)? = nil
    ) {
        self.command = command
        self.replyPromise = replyPromise
        self.preliminaryReplyHandler = preliminaryReplyHandler
    }
}

/// A `ChannelDuplexHandler` that implements the client side of the FTP control connection.
///
/// The handler waits for the server's greeting, then sends ``FTPClientRequest``s one at a time,
/// matching each with its replies. Commands written before the greeting, or while another command
/// is outstanding, are queued. Data connections are not managed by this handler: open them
/// yourself using the host-port from a `PASV`/`EPSV` reply.
public final class NIOFTPClientHandler {
    private typealias Pending = (request: FTPClientRequest, writePromise: EventLoopPromise<Void>?)

    private var stateMachine: FTPClientStateMachine<Pending>
    private var parser: FTPReplyParser
    private var greetingPromise: EventLoopPromise<FTPReply>?
    private var pendingFlush: Bool = false
    private var context: ChannelHandlerContext?

    /// Construct a new ``NIOFTPClientHandler``.
    ///
    /// - parameters:
    ///     - greetingPromise: Succeeded with the server's `220` greeting, or failed if the server refuses the connection.
    ///     - limits: Limits applied when parsing replies.
    public init(greetingPromise: EventLoopPromise<FTPReply>? = nil, limits: FTPParserLimits = FTPParserLimits()) {
        self.stateMachine = FTPClientStateMachine()
        self.parser = FTPReplyParser(limits: limits)
        self.greetingPromise = greetingPromise
    }
}

@available(*, unavailable)
extension NIOFTPClientHandler: Sendable {}

extension NIOFTPClientHandler: ChannelDuplexHandler {
    public typealias InboundIn = ByteBuffer
    public typealias InboundOut = Never
    public typealias OutboundIn = FTPClientRequest
    public typealias OutboundOut = ByteBuffer

    public func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
    }

    public func handlerRemoved(context: ChannelHandlerContext) {
        self.context = nil
        self.failAll(NIOFTPError.handlerRemoved)
    }

    public func channelInactive(context: ChannelHandlerContext) {
        self.failAll(NIOFTPError.connectionClosed)
        context.fireChannelInactive()
    }

    /// Errors from earlier handlers, such as a TLS handshake failure, are fatal to the control
    /// connection: outstanding commands fail with the error itself, and the channel is closed.
    public func errorCaught(context: ChannelHandlerContext, error: Error) {
        self.failAll(error)
        context.fireErrorCaught(error)
        context.close(promise: nil)
    }

    public func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var bytes = self.unwrapInboundIn(data)
        self.parser.append(bytes: &bytes)

        do {
            while let reply = try self.parser.nextReply() {
                try self.process(reply, context: context)
            }
        } catch {
            // The control connection is out of sync and cannot be recovered.
            self.failAll(error)
            context.fireErrorCaught(error)
            context.close(promise: nil)
        }
    }

    public func channelReadComplete(context: ChannelHandlerContext) {
        if self.pendingFlush {
            self.pendingFlush = false
            context.flush()
        }
        context.fireChannelReadComplete()
    }

    public func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let request = self.unwrapOutboundIn(data)
        switch self.stateMachine.send(request.command, request: (request, promise)) {
        case .write:
            self.writeCommand(request.command, writePromise: promise, context: context)
        case .queued:
            ()
        case .fail(let error):
            promise?.fail(error)
            request.replyPromise?.fail(error)
        }
    }

    private func process(_ reply: FTPReply, context: ChannelHandlerContext) throws {
        switch try self.stateMachine.receive(reply) {
        case .greetingDelayed:
            ()
        case .greetingReceived(let greeting, let next):
            self.greetingPromise?.succeed(greeting)
            self.greetingPromise = nil
            if let next {
                self.writeCommand(next.command, writePromise: next.request.writePromise, context: context)
                self.pendingFlush = true
            }
        case .greetingRefused(let error, let failing):
            self.greetingPromise?.fail(error)
            self.greetingPromise = nil
            for pending in failing {
                pending.writePromise?.fail(error)
                pending.request.replyPromise?.fail(error)
            }
            context.close(promise: nil)
        case .preliminary(let pending, let reply):
            pending.request.preliminaryReplyHandler?(reply)
        case .complete(let pending, let reply, let next):
            // Write the next command before completing the promise so that ordering is preserved
            // if the promise's callbacks send further commands.
            if let next {
                self.writeCommand(next.command, writePromise: next.request.writePromise, context: context)
                self.pendingFlush = true
            }
            pending.request.replyPromise?.succeed(reply)
        }
    }

    private func writeCommand(_ command: FTPCommand, writePromise: EventLoopPromise<Void>?, context: ChannelHandlerContext) {
        var buffer = context.channel.allocator.buffer(capacity: command.line.utf8.count + 2)
        do {
            try buffer.writeFTPLine(command.line)
        } catch {
            // Only reachable if an argument contains CR or LF. Sending it would desynchronise the
            // connection, so fail everything.
            writePromise?.fail(error)
            self.failAll(error)
            context.fireErrorCaught(error)
            context.close(promise: nil)
            return
        }
        context.write(self.wrapOutboundOut(buffer), promise: writePromise)
    }

    private func failAll(_ error: Error) {
        self.greetingPromise?.fail(error)
        self.greetingPromise = nil
        for pending in self.stateMachine.close() {
            pending.writePromise?.fail(error)
            pending.request.replyPromise?.fail(error)
        }
    }
}

extension Channel {
    /// Send an FTP command through the ``NIOFTPClientHandler`` in this channel's pipeline.
    ///
    /// Safe to call from any thread.
    ///
    /// - parameters:
    ///     - command: The command to send.
    ///     - preliminaryReplyHandler: Called on the event loop with each preliminary (1xx) reply.
    /// - returns: A future for the final reply. Negative (4xx/5xx) replies succeed the future.
    public func sendFTPCommand(
        _ command: FTPCommand,
        preliminaryReplyHandler: (@Sendable (FTPReply) -> Void)? = nil
    ) -> EventLoopFuture<FTPReply> {
        let promise = self.eventLoop.makePromise(of: FTPReply.self)
        let request = FTPClientRequest(
            command: command,
            replyPromise: promise,
            preliminaryReplyHandler: preliminaryReplyHandler
        )
        self.writeAndFlush(request).cascadeFailure(to: promise)
        return promise.futureResult
    }
}

extension FTPReply {
    /// Whether this is a positive (1xx, 2xx or 3xx) reply.
    public var isPositive: Bool { !self.code.isNegative }

    /// Return this reply if it is positive, otherwise throw ``NIOFTPError/ErrorType/negativeReply``.
    @discardableResult
    public func requirePositive() throws -> FTPReply {
        guard self.isPositive else {
            throw NIOFTPError.negativeReply(self)
        }
        return self
    }
}
