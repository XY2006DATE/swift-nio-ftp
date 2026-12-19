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

extension ByteBuffer {
    /// Read one line terminated by CRLF (or a bare LF, which many implementations send) from the buffer.
    ///
    /// Returns `nil` without moving the reader index if no complete line is available. The terminator is
    /// consumed but not returned. Bytes that are not valid UTF-8 are replaced, as permitted by RFC 2640.
    ///
    /// - throws: ``NIOFTPError/ErrorType/lineTooLong`` if more than `maximumLength` bytes arrive without a terminator.
    internal mutating func readFTPLine(maximumLength: Int) throws -> String? {
        let view = self.readableBytesView
        guard let newline = view.firstIndex(of: UInt8(ascii: "\n")) else {
            if view.count > maximumLength {
                throw NIOFTPError.lineTooLong(limit: maximumLength)
            }
            return nil
        }

        var lineLength = newline - view.startIndex
        if lineLength > maximumLength {
            throw NIOFTPError.lineTooLong(limit: maximumLength)
        }
        if lineLength > 0, view[newline - 1] == UInt8(ascii: "\r") {
            lineLength -= 1
        }

        let bytes = self.readBytes(length: lineLength)!
        self.moveReaderIndex(forwardBy: newline - view.startIndex - lineLength + 1)
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Write an FTP line, appending CRLF.
    ///
    /// - throws: if `line` contains a CR or LF, which would let it smuggle a second command or reply.
    @discardableResult
    internal mutating func writeFTPLine(_ line: String) throws -> Int {
        guard !line.utf8.contains(where: { $0 == UInt8(ascii: "\r") || $0 == UInt8(ascii: "\n") }) else {
            throw NIOFTPError.invalidCommand(reason: "line contains CR or LF: \(line.debugDescription)")
        }
        return self.writeString(line) + self.writeString("\r\n")
    }
}
