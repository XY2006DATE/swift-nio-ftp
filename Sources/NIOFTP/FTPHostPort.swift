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

/// A host and port used to set up an FTP data connection.
///
/// This is carried by the `PORT` and `EPRT` commands and by the `227` (PASV) and `229` (EPSV) replies.
public struct FTPHostPort: Hashable, Sendable {
    /// The textual IP address of the host. For the result of an EPSV reply this is empty: the
    /// data connection goes to the same host as the control connection.
    public var host: String

    /// The TCP port.
    public var port: Int

    /// Create a host-port.
    public init(host: String, port: Int) {
        self.host = host
        self.port = port
    }

    /// Whether ``host`` is an IPv6 address.
    public var isIPv6: Bool { self.host.contains(":") }
}

// MARK: - PORT / PASV (RFC 959)

extension FTPHostPort {
    /// The `h1,h2,h3,h4,p1,p2` form used by `PORT` and the `227` reply. IPv4 only.
    internal var portArgument: String {
        let octets = self.host.split(separator: ".").joined(separator: ",")
        return "\(octets),\(self.port >> 8),\(self.port & 0xFF)"
    }

    /// Parse the `h1,h2,h3,h4,p1,p2` argument of a `PORT` command.
    public init(portArgument: String) throws {
        let fields = portArgument.split(separator: ",", omittingEmptySubsequences: false)
        let numbers = fields.compactMap { field -> Int? in
            let trimmed = field.trimmingFTPWhitespace()
            guard !trimmed.isEmpty, trimmed.utf8.count <= 3, let n = Int(trimmed), (0...255).contains(n) else {
                return nil
            }
            return n
        }
        guard fields.count == 6, numbers.count == 6 else {
            throw NIOFTPError.invalidHostPort(portArgument)
        }
        self.host = numbers[0..<4].map(String.init).joined(separator: ".")
        self.port = numbers[4] << 8 | numbers[5]
    }

    /// Parse the host-port from a `227 Entering Passive Mode (h1,h2,h3,h4,p1,p2)` reply.
    ///
    /// The parenthesised form is preferred, but as RFC 1123 notes servers vary, so the first run of
    /// six comma-separated numbers anywhere in the text is accepted.
    public init(passiveReply reply: FTPReply) throws {
        guard reply.code == .enteringPassiveMode else {
            throw NIOFTPError.invalidHostPort(reply.description)
        }
        let text = reply.lines[0]
        // Find the first digit, then take the maximal run of digits, commas and spaces.
        guard let start = text.firstIndex(where: { $0.isASCII && $0.isNumber }) else {
            throw NIOFTPError.invalidHostPort(text)
        }
        let candidate = text[start...].prefix(while: { ($0.isASCII && $0.isNumber) || $0 == "," || $0 == " " })
        try self.init(portArgument: String(candidate).trimmingFTPWhitespace())
    }
}

// MARK: - EPRT / EPSV (RFC 2428)

extension FTPHostPort {
    /// The `|proto|addr|port|` form used by `EPRT`.
    internal var eprtArgument: String {
        "|\(self.isIPv6 ? 2 : 1)|\(self.host)|\(self.port)|"
    }

    /// Parse the `|proto|addr|port|` argument of an `EPRT` command.
    public init(eprtArgument: String) throws {
        guard let delimiter = eprtArgument.first, (33...126).contains(delimiter.asciiValue ?? 0) else {
            throw NIOFTPError.invalidHostPort(eprtArgument)
        }
        let fields = eprtArgument.split(separator: delimiter, omittingEmptySubsequences: false)
        // "" proto addr port ""
        guard fields.count == 5, fields[0].isEmpty, fields[4].isEmpty,
            let proto = Int(fields[1]), proto == 1 || proto == 2,
            !fields[2].isEmpty,
            let port = Int(fields[3]), (1...65535).contains(port)
        else {
            throw NIOFTPError.invalidHostPort(eprtArgument)
        }
        let host = String(fields[2])
        guard (proto == 2) == host.contains(":") else {
            throw NIOFTPError.invalidHostPort(eprtArgument)
        }
        self.host = host
        self.port = port
    }

    /// Parse the port from a `229 Entering Extended Passive Mode (|||port|)` reply.
    ///
    /// The returned value has an empty ``host``: connect to the host of the control connection.
    public init(extendedPassiveReply reply: FTPReply) throws {
        guard reply.code == .enteringExtendedPassiveMode else {
            throw NIOFTPError.invalidHostPort(reply.description)
        }
        let text = reply.lines[0]
        guard let open = text.firstIndex(of: "("), let close = text[open...].firstIndex(of: ")") else {
            throw NIOFTPError.invalidHostPort(text)
        }
        let inner = text[text.index(after: open)..<close]
        guard let delimiter = inner.first else {
            throw NIOFTPError.invalidHostPort(text)
        }
        let fields = inner.split(separator: delimiter, omittingEmptySubsequences: false)
        guard fields.count == 5, fields[0].isEmpty, fields[1].isEmpty, fields[2].isEmpty, fields[4].isEmpty,
            let port = Int(fields[3]), (1...65535).contains(port)
        else {
            throw NIOFTPError.invalidHostPort(text)
        }
        self.host = ""
        self.port = port
    }
}

// MARK: - Reply construction helpers for servers

extension FTPReply {
    /// Construct a `227 Entering Passive Mode (h1,h2,h3,h4,p1,p2).` reply.
    public static func enteringPassiveMode(_ hostPort: FTPHostPort) -> FTPReply {
        FTPReply(code: .enteringPassiveMode, "Entering Passive Mode (\(hostPort.portArgument)).")
    }

    /// Construct a `229 Entering Extended Passive Mode (|||port|)` reply.
    public static func enteringExtendedPassiveMode(port: Int) -> FTPReply {
        FTPReply(code: .enteringExtendedPassiveMode, "Entering Extended Passive Mode (|||\(port)|)")
    }
}

extension Substring {
    internal func trimmingFTPWhitespace() -> String {
        String(self.drop(while: { $0 == " " || $0 == "\t" }).reversed().drop(while: { $0 == " " || $0 == "\t" }).reversed())
    }
}

extension String {
    internal func trimmingFTPWhitespace() -> String {
        Substring(self).trimmingFTPWhitespace()
    }
}
