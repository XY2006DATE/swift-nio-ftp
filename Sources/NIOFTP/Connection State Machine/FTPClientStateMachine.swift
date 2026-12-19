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

/// The state machine that matches replies to commands on the client side of an FTP control connection.
///
/// FTP is a strict request/response protocol: each command gets zero or more preliminary (1xx)
/// replies followed by exactly one final reply. The connection starts with an unsolicited greeting.
/// This state machine has no I/O: it is generic over the request type so that it can be tested
/// without promises, and returns what the owning handler should do.
///
/// Commands are sent one at a time; later commands are queued until the outstanding one completes.
/// The exception is `ABOR`, which is sent immediately because its purpose is to interrupt the
/// outstanding transfer. Its reply arrives after the reply of the command it aborted.
struct FTPClientStateMachine<Request> {
    enum State {
        case awaitingGreeting
        case ready
        case closed
    }

    private(set) var state: State = .awaitingGreeting

    /// Requests written to the network, awaiting a final reply, in order.
    private var inFlight: CircularBuffer<(command: FTPCommand, request: Request)> = CircularBuffer(initialCapacity: 2)

    /// Requests not yet written to the network.
    private var queued: CircularBuffer<(command: FTPCommand, request: Request)> = CircularBuffer(initialCapacity: 4)

    enum SendAction {
        /// Write this command now.
        case write
        /// The command has been queued and will be returned from a later ``receive(_:)``.
        case queued
        /// The connection is closed: fail the request.
        case fail(NIOFTPError)
    }

    enum ReceiveAction {
        /// The server is not yet ready (120). Nothing to do.
        case greetingDelayed(FTPReply)
        /// The server is ready. Write `next`, if present, which was queued awaiting the greeting.
        case greetingReceived(FTPReply, next: (command: FTPCommand, request: Request)?)
        /// The server refused the connection. Fail the greeting and all requests, and close.
        case greetingRefused(NIOFTPError, failing: [Request])
        /// A preliminary reply to the outstanding request.
        case preliminary(Request, FTPReply)
        /// The final reply to a request. Succeed it, then write `next` if present.
        case complete(Request, FTPReply, next: (command: FTPCommand, request: Request)?)
    }

    mutating func send(_ command: FTPCommand, request: Request) -> SendAction {
        switch self.state {
        case .closed:
            return .fail(.connectionClosed)
        case .awaitingGreeting:
            self.queued.append((command, request))
            return .queued
        case .ready:
            if self.inFlight.isEmpty || (command == .abor && self.queued.isEmpty) {
                self.inFlight.append((command, request))
                return .write
            }
            self.queued.append((command, request))
            return .queued
        }
    }

    mutating func receive(_ reply: FTPReply) throws -> ReceiveAction {
        switch self.state {
        case .closed:
            throw NIOFTPError.unexpectedReply(reply)

        case .awaitingGreeting:
            if reply.code == .serviceReadyInMinutes {
                return .greetingDelayed(reply)
            }
            if reply.code.category == .positiveCompletion {
                self.state = .ready
                let next = self.queued.popFirst()
                if let next {
                    self.inFlight.append(next)
                }
                return .greetingReceived(reply, next: next)
            }
            let failing = self.close()
            return .greetingRefused(.serviceNotAvailable(reply), failing: failing)

        case .ready:
            guard let head = self.inFlight.first else {
                throw NIOFTPError.unexpectedReply(reply)
            }
            if reply.code.isPreliminary {
                return .preliminary(head.request, reply)
            }
            self.inFlight.removeFirst()
            let next = self.inFlight.isEmpty ? self.queued.popFirst() : nil
            if let next {
                self.inFlight.append(next)
            }
            return .complete(head.request, reply, next: next)
        }
    }

    /// Mark the connection closed, returning every request that has not received a final reply.
    mutating func close() -> [Request] {
        self.state = .closed
        var failing = self.inFlight.map { $0.request }
        failing.append(contentsOf: self.queued.map { $0.request })
        self.inFlight.removeAll()
        self.queued.removeAll()
        return failing
    }
}
