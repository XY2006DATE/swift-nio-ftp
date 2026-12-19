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

/// Limits applied when parsing data from the control connection.
public struct FTPParserLimits: Hashable, Sendable {
    /// The longest line accepted, in bytes, excluding the terminator.
    public var maximumLineLength: Int

    /// The most lines accepted in a single multi-line reply.
    public var maximumReplyLines: Int

    public init(maximumLineLength: Int = 8192, maximumReplyLines: Int = 10_000) {
        self.maximumLineLength = maximumLineLength
        self.maximumReplyLines = maximumReplyLines
    }
}

/// An incremental parser for FTP replies (RFC 959 section 4.2), used on the client side.
///
/// Feed it bytes with ``append(bytes:)`` and pull complete replies with ``nextReply()``.
/// Multi-line replies (`123-first line` … `123 last line`) are assembled into a single ``FTPReply``.
public struct FTPReplyParser: Sendable {
    private var buffer: ByteBuffer
    private let limits: FTPParserLimits

    /// The multi-line reply currently being assembled, if any.
    private var partial: (code: FTPReplyCode, lines: [String])?

    public init(limits: FTPParserLimits = FTPParserLimits()) {
        self.buffer = ByteBuffer()
        self.limits = limits
    }

    /// Buffer more bytes received from the network.
    public mutating func append(bytes: inout ByteBuffer) {
        if self.buffer.readableBytes == 0 {
            self.buffer = bytes
        } else {
            self.buffer.writeBuffer(&bytes)
        }
        self.buffer.discardReadBytes()
    }

    /// Parse the next complete reply, or return `nil` if more bytes are needed.
    public mutating func nextReply() throws -> FTPReply? {
        while let line = try self.buffer.readFTPLine(maximumLength: self.limits.maximumLineLength) {
            if let reply = try self.process(line: line) {
                return reply
            }
        }
        return nil
    }

    private mutating func process(line: String) throws -> FTPReply? {
        let parsed = Self.parseCodeLine(line)

        if var partial = self.partial {
            // Within a multi-line reply: the reply ends at a line with the same code followed by a space.
            if let parsed, parsed.code == partial.code, parsed.separator != "-" {
                partial.lines.append(parsed.text)
                self.partial = nil
                return FTPReply(code: partial.code, lines: partial.lines)
            }

            // Intermediate line. Some servers prefix every line with "123-"; strip that for convenience.
            if let parsed, parsed.code == partial.code, parsed.separator == "-" {
                partial.lines.append(parsed.text)
            } else {
                partial.lines.append(line)
            }
            guard partial.lines.count < self.limits.maximumReplyLines else {
                throw NIOFTPError.invalidReply(reason: "multi-line reply exceeds \(self.limits.maximumReplyLines) lines")
            }
            self.partial = partial
            return nil
        }

        guard let parsed else {
            throw NIOFTPError.invalidReply(reason: "expected reply code: \(line.debugDescription)")
        }
        if parsed.separator == "-" {
            self.partial = (parsed.code, [parsed.text])
            return nil
        }
        return FTPReply(code: parsed.code, lines: [parsed.text])
    }

    /// Parse `ddd`, `ddd text` or `ddd-text`. Returns nil if the line does not start with a valid reply code.
    private static func parseCodeLine(_ line: String) -> (code: FTPReplyCode, separator: Character?, text: String)? {
        let utf8 = line.utf8
        guard utf8.count >= 3 else { return nil }
        var value = 0
        var index = utf8.startIndex
        for _ in 0..<3 {
            let byte = utf8[index]
            guard (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) else { return nil }
            value = value * 10 + Int(byte - UInt8(ascii: "0"))
            index = utf8.index(after: index)
        }
        guard let code = FTPReplyCode(rawValue: value) else { return nil }

        if index == utf8.endIndex {
            return (code, nil, "")
        }
        let separatorByte = utf8[index]
        guard separatorByte == UInt8(ascii: " ") || separatorByte == UInt8(ascii: "-") else { return nil }
        let text = String(line[utf8.index(after: index)...])
        return (code, Character(Unicode.Scalar(separatorByte)), text)
    }
}

/// An incremental parser for FTP commands, used on the server side.
public struct FTPCommandParser: Sendable {
    private var buffer: ByteBuffer
    private let limits: FTPParserLimits

    public init(limits: FTPParserLimits = FTPParserLimits()) {
        self.buffer = ByteBuffer()
        self.limits = limits
    }

    /// Buffer more bytes received from the network.
    public mutating func append(bytes: inout ByteBuffer) {
        if self.buffer.readableBytes == 0 {
            self.buffer = bytes
        } else {
            self.buffer.writeBuffer(&bytes)
        }
        self.buffer.discardReadBytes()
    }

    /// Parse the next complete command, or return `nil` if more bytes are needed.
    ///
    /// Blank lines are skipped. A malformed command throws, but the line is consumed, so parsing
    /// may continue with the next line after the error is handled (for example by replying `501`).
    public mutating func nextCommand() throws -> FTPCommand? {
        while let line = try self.buffer.readFTPLine(maximumLength: self.limits.maximumLineLength) {
            let stripped = Self.stripTelnetControls(line)
            if stripped.isEmpty {
                continue
            }
            return try FTPCommand(parsing: stripped)
        }
        return nil
    }

    /// Clients send Telnet IP/Synch sequences (IAC IP, IAC DM) before ABOR. Those arrive as bytes
    /// 0xFF 0xF4 0xFF 0xF2, which after lossy UTF-8 decoding become replacement characters. Drop them.
    private static func stripTelnetControls(_ line: String) -> String {
        String(line.unicodeScalars.drop(while: { $0 == "\u{FFFD}" || $0.value < 0x20 }))
    }
}
