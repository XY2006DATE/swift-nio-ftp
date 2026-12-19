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

/// One entry of an `MLSD` listing or `MLST` reply (RFC 3659 section 7).
///
/// For example `type=file;size=1024;modify=20260101120000; report.pdf`.
public struct FTPFacts: Hashable, Sendable {
    /// The file name, which may contain spaces and semicolons.
    public var name: String

    /// The facts, keyed by lower-cased fact name. Values are as sent.
    public var facts: [String: String]

    public init(name: String, facts: [String: String]) {
        self.name = name
        self.facts = facts
    }

    /// Parse one line of an `MLSD` listing.
    public init(parsing line: String) throws {
        // The facts end at the first space; everything after it is the name.
        guard let space = line.firstIndex(of: " ") else {
            throw NIOFTPError.invalidReply(reason: "MLSx line without name: \(line.debugDescription)")
        }
        var facts: [String: String] = [:]
        for fact in line[..<space].split(separator: ";") {
            guard let equals = fact.firstIndex(of: "=") else {
                throw NIOFTPError.invalidReply(reason: "malformed MLSx fact: \(fact)")
            }
            facts[fact[..<equals].lowercased()] = String(fact[fact.index(after: equals)...])
        }
        self.name = String(line[line.index(after: space)...])
        self.facts = facts
    }

    /// The `type` fact: `file`, `dir`, `cdir`, `pdir`, or an OS-specific value.
    public var type: String? { self.facts["type"]?.lowercased() }

    /// Whether this entry is a directory (including the `cdir`/`pdir` entries for `.` and `..`).
    public var isDirectory: Bool {
        guard let type = self.type else { return false }
        return type == "dir" || type == "cdir" || type == "pdir"
    }

    /// The `size` fact, in octets.
    public var size: UInt64? { self.facts["size"].flatMap { UInt64($0) } }

    /// The `modify` fact, as the raw `YYYYMMDDHHMMSS[.sss]` UTC timestamp.
    public var modify: String? { self.facts["modify"] }

    /// Parse a whole `MLSD` listing as received on the data connection.
    public static func parseListing(_ text: String) throws -> [FTPFacts] {
        try text.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" || $0 == "\r" })
            .filter { !$0.isEmpty }
            .map { try FTPFacts(parsing: String($0)) }
    }
}
