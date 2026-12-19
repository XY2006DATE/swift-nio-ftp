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

/// A `ChannelDuplexHandler` for the server side of the FTP control connection.
///
/// Inbound, it turns bytes into ``FTPCommand``s. Outbound, it turns ``FTPReply``s into bytes.
///
/// A malformed command is reported with `fireErrorCaught` as a ``NIOFTPError`` of type
/// ``NIOFTPError/ErrorType/invalidCommand``; the connection stays usable and the next handler
/// should answer with `500` or `501`. A line longer than the limit is fatal and closes the connection.
public final class NIOFTPServerCodec {
    private var parser: FTPCommandParser

    /// Construct a new ``NIOFTPServerCodec``.
    public init(limits: FTPParserLimits = FTPParserLimits()) {
        self.parser = FTPCommandParser(limits: limits)
    }
}

@available(*, unavailable)
extension NIOFTPServerCodec: Sendable {}

extension NIOFTPServerCodec: ChannelDuplexHandler {
    public typealias InboundIn = ByteBuffer
    public typealias InboundOut = FTPCommand
    public typealias OutboundIn = FTPReply
    public typealias OutboundOut = ByteBuffer

    public func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var bytes = self.unwrapInboundIn(data)
        self.parser.append(bytes: &bytes)

        while true {
            do {
                guard let command = try self.parser.nextCommand() else { return }
                context.fireChannelRead(self.wrapInboundOut(command))
            } catch let error as NIOFTPError where error.type == .invalidCommand {
                context.fireErrorCaught(error)
            } catch {
                context.fireErrorCaught(error)
                context.close(promise: nil)
                return
            }
        }
    }

    public func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let reply = self.unwrapOutboundIn(data)
        var buffer = context.channel.allocator.buffer(capacity: 64)
        do {
            try buffer.writeFTPReply(reply)
        } catch {
            promise?.fail(error)
            return
        }
        context.write(self.wrapOutboundOut(buffer), promise: promise)
    }
}

extension ByteBuffer {
    /// Serialize a reply. Multi-line replies use the `123-` … `123 ` form; intermediate lines that
    /// begin with a digit are indented by one space so they cannot be mistaken for the final line.
    @discardableResult
    public mutating func writeFTPReply(_ reply: FTPReply) throws -> Int {
        let code = reply.code.description
        var written = 0
        for (index, line) in reply.lines.enumerated() {
            if index == reply.lines.count - 1 {
                written += try self.writeFTPLine("\(code) \(line)")
            } else if index == 0 {
                written += try self.writeFTPLine("\(code)-\(line)")
            } else if line.first?.isNumber == true {
                written += try self.writeFTPLine(" \(line)")
            } else {
                written += try self.writeFTPLine(line)
            }
        }
        return written
    }

    /// Serialize a command line, appending CRLF.
    @discardableResult
    public mutating func writeFTPCommand(_ command: FTPCommand) throws -> Int {
        try self.writeFTPLine(command.line)
    }
}
