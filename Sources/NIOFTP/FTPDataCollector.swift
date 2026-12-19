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

/// A handler for an FTP data connection that buffers everything received until the peer closes it.
///
/// In stream mode (the default `MODE S`), the end of a transfer is signalled by closing the data
/// connection, so the promise is succeeded on `channelInactive`.
public final class FTPDataCollector: ChannelInboundHandler {
    public typealias InboundIn = ByteBuffer

    private var buffer: ByteBuffer?
    private let promise: EventLoopPromise<ByteBuffer>
    private let maximumSize: Int
    private var completed = false

    /// - parameters:
    ///     - promise: Succeeded with all received bytes when the connection closes.
    ///     - maximumSize: The most bytes to buffer before failing the promise and closing.
    public init(promise: EventLoopPromise<ByteBuffer>, maximumSize: Int = 64 * 1024 * 1024) {
        self.promise = promise
        self.maximumSize = maximumSize
    }

    public func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !self.completed else { return }
        var bytes = self.unwrapInboundIn(data)
        if self.buffer == nil {
            self.buffer = bytes
        } else {
            self.buffer!.writeBuffer(&bytes)
        }
        if self.buffer!.readableBytes > self.maximumSize {
            self.complete(.failure(NIOFTPError.dataTooLarge(limit: self.maximumSize)))
            context.close(promise: nil)
        }
    }

    public func channelInactive(context: ChannelHandlerContext) {
        self.complete(.success(self.buffer ?? context.channel.allocator.buffer(capacity: 0)))
        context.fireChannelInactive()
    }

    public func handlerRemoved(context: ChannelHandlerContext) {
        self.complete(.failure(NIOFTPError.handlerRemoved))
    }

    public func errorCaught(context: ChannelHandlerContext, error: Error) {
        self.complete(.failure(error))
        context.close(promise: nil)
    }

    private func complete(_ result: Result<ByteBuffer, Error>) {
        guard !self.completed else { return }
        self.completed = true
        self.buffer = nil
        self.promise.completeWith(result)
    }
}

@available(*, unavailable)
extension FTPDataCollector: Sendable {}
