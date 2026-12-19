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

/// An error thrown by NIOFTP.
///
/// Like `NIOSSHError`, ``NIOFTPError`` is composed of an extensible ``NIOFTPError/type``, which
/// identifies the kind of error programmatically, and opaque diagnostic data used when logging.
///
/// ``NIOFTPError`` is deliberately not `Equatable`: compare the ``NIOFTPError/type`` instead.
public struct NIOFTPError: Error {
    /// The type of this error, used to identify the kind of error that has been thrown.
    public var type: ErrorType

    /// The reply that caused this error, if the error was caused by a reply from the server.
    public var reply: FTPReply?

    private var diagnostics: String?

    internal init(type: ErrorType, reply: FTPReply? = nil, diagnostics: String? = nil) {
        self.type = type
        self.reply = reply
        self.diagnostics = diagnostics
    }
}

// MARK: - Internal helper functions for error construction.

extension NIOFTPError {
    @inline(never)
    internal static func invalidReply(reason: String) -> NIOFTPError {
        NIOFTPError(type: .invalidReply, diagnostics: reason)
    }

    @inline(never)
    internal static func invalidCommand(reason: String) -> NIOFTPError {
        NIOFTPError(type: .invalidCommand, diagnostics: reason)
    }

    @inline(never)
    internal static func lineTooLong(limit: Int) -> NIOFTPError {
        NIOFTPError(type: .lineTooLong, diagnostics: "line exceeds \(limit) bytes")
    }

    @inline(never)
    internal static func unexpectedReply(_ reply: FTPReply) -> NIOFTPError {
        NIOFTPError(type: .unexpectedReply, reply: reply, diagnostics: "no command is awaiting a reply")
    }

    @inline(never)
    internal static func serviceNotAvailable(_ reply: FTPReply) -> NIOFTPError {
        NIOFTPError(type: .serviceNotAvailable, reply: reply, diagnostics: nil)
    }

    @inline(never)
    internal static func invalidHostPort(_ text: String) -> NIOFTPError {
        NIOFTPError(type: .invalidHostPort, diagnostics: text)
    }

    /// Construct an error for a negative (4xx/5xx) reply, for use by code that wants to treat such replies as failures.
    @inline(never)
    public static func negativeReply(_ reply: FTPReply) -> NIOFTPError {
        NIOFTPError(type: .negativeReply, reply: reply, diagnostics: nil)
    }

    @inline(never)
    public static func dataTooLarge(limit: Int) -> NIOFTPError {
        NIOFTPError(type: .dataTooLarge, diagnostics: "data exceeds \(limit) bytes")
    }

    internal static let connectionClosed = NIOFTPError(type: .connectionClosed)

    internal static let handlerRemoved = NIOFTPError(type: .handlerRemoved)
}

// MARK: - NIOFTPError CustomStringConvertible conformance.

extension NIOFTPError: CustomStringConvertible {
    public var description: String {
        var parts = ["NIOFTPError.\(self.type)"]
        if let reply = self.reply {
            parts.append("reply: \(reply)")
        }
        if let diagnostics = self.diagnostics {
            parts.append(diagnostics)
        }
        return parts.joined(separator: ": ")
    }
}

// MARK: - Definition of NIOFTPError.ErrorType

extension NIOFTPError {
    /// The types of ``NIOFTPError`` that can be encountered.
    public struct ErrorType: Sendable {
        private enum Base: Hashable, Sendable {
            case invalidReply
            case invalidCommand
            case lineTooLong
            case unexpectedReply
            case serviceNotAvailable
            case invalidHostPort
            case negativeReply
            case connectionClosed
            case handlerRemoved
            case dataTooLarge
        }

        private var base: Base

        private init(_ base: Base) {
            self.base = base
        }

        /// The peer sent a reply that could not be parsed.
        public static let invalidReply: ErrorType = .init(.invalidReply)

        /// The peer sent a command that could not be parsed.
        public static let invalidCommand: ErrorType = .init(.invalidCommand)

        /// The peer sent a line longer than the configured maximum.
        public static let lineTooLong: ErrorType = .init(.lineTooLong)

        /// The server sent a reply when no command was outstanding.
        public static let unexpectedReply: ErrorType = .init(.unexpectedReply)

        /// The server refused the connection in its greeting.
        public static let serviceNotAvailable: ErrorType = .init(.serviceNotAvailable)

        /// A PORT/PASV/EPRT/EPSV host-port specification could not be parsed.
        public static let invalidHostPort: ErrorType = .init(.invalidHostPort)

        /// The server replied with a negative completion reply.
        public static let negativeReply: ErrorType = .init(.negativeReply)

        /// The connection was closed while a command was outstanding.
        public static let connectionClosed: ErrorType = .init(.connectionClosed)

        /// The handler was removed from the pipeline while a command was outstanding.
        public static let handlerRemoved: ErrorType = .init(.handlerRemoved)

        /// A data connection delivered more bytes than the configured maximum.
        public static let dataTooLarge: ErrorType = .init(.dataTooLarge)
    }
}

extension NIOFTPError.ErrorType: Hashable {}

extension NIOFTPError.ErrorType: CustomStringConvertible {
    public var description: String {
        String(describing: self.base)
    }
}
