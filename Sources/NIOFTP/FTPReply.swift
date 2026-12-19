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

/// A three-digit FTP reply code, as defined by RFC 959 section 4.2.
public struct FTPReplyCode: Hashable, Sendable {
    /// The numeric value of the code, between 100 and 599 inclusive.
    public let rawValue: Int

    /// Create a reply code. Returns `nil` if the value is not a valid FTP reply code.
    public init?(rawValue: Int) {
        guard (100...599).contains(rawValue) else { return nil }
        self.rawValue = rawValue
    }

    internal init(unchecked: Int) {
        self.rawValue = unchecked
    }

    /// The category of an FTP reply, given by its first digit.
    public enum Category: Hashable, Sendable {
        /// 1yz: the action is being started; expect another reply before sending a new command.
        case positivePreliminary
        /// 2yz: the action has been successfully completed.
        case positiveCompletion
        /// 3yz: the command was accepted, but more information is needed.
        case positiveIntermediate
        /// 4yz: the command was not accepted, but the error is temporary.
        case transientNegative
        /// 5yz: the command was not accepted, and the error is permanent.
        case permanentNegative
    }

    /// The category of this reply code.
    public var category: Category {
        switch self.rawValue / 100 {
        case 1: return .positivePreliminary
        case 2: return .positiveCompletion
        case 3: return .positiveIntermediate
        case 4: return .transientNegative
        default: return .permanentNegative
        }
    }

    /// Whether this reply is a preliminary (1xx) reply, after which a further reply will follow.
    public var isPreliminary: Bool { self.category == .positivePreliminary }

    /// Whether this reply is a 4xx or 5xx reply.
    public var isNegative: Bool {
        self.category == .transientNegative || self.category == .permanentNegative
    }
}

extension FTPReplyCode {
    public static let restartMarker = FTPReplyCode(unchecked: 110)
    public static let serviceReadyInMinutes = FTPReplyCode(unchecked: 120)
    public static let dataConnectionAlreadyOpen = FTPReplyCode(unchecked: 125)
    public static let fileStatusOK = FTPReplyCode(unchecked: 150)

    public static let commandOK = FTPReplyCode(unchecked: 200)
    public static let commandNotImplementedSuperfluous = FTPReplyCode(unchecked: 202)
    public static let systemStatus = FTPReplyCode(unchecked: 211)
    public static let directoryStatus = FTPReplyCode(unchecked: 212)
    public static let fileStatus = FTPReplyCode(unchecked: 213)
    public static let helpMessage = FTPReplyCode(unchecked: 214)
    public static let systemType = FTPReplyCode(unchecked: 215)
    public static let serviceReady = FTPReplyCode(unchecked: 220)
    public static let serviceClosingControlConnection = FTPReplyCode(unchecked: 221)
    public static let dataConnectionOpen = FTPReplyCode(unchecked: 225)
    public static let closingDataConnection = FTPReplyCode(unchecked: 226)
    public static let enteringPassiveMode = FTPReplyCode(unchecked: 227)
    public static let enteringExtendedPassiveMode = FTPReplyCode(unchecked: 229)
    public static let userLoggedIn = FTPReplyCode(unchecked: 230)
    public static let securityExchangeComplete = FTPReplyCode(unchecked: 234)
    public static let fileActionOK = FTPReplyCode(unchecked: 250)
    public static let pathnameCreated = FTPReplyCode(unchecked: 257)

    public static let userNameOKNeedPassword = FTPReplyCode(unchecked: 331)
    public static let needAccount = FTPReplyCode(unchecked: 332)
    public static let fileActionPendingFurtherInformation = FTPReplyCode(unchecked: 350)

    public static let serviceNotAvailable = FTPReplyCode(unchecked: 421)
    public static let cannotOpenDataConnection = FTPReplyCode(unchecked: 425)
    public static let connectionClosedTransferAborted = FTPReplyCode(unchecked: 426)
    public static let fileActionNotTakenUnavailable = FTPReplyCode(unchecked: 450)
    public static let actionAbortedLocalError = FTPReplyCode(unchecked: 451)
    public static let insufficientStorage = FTPReplyCode(unchecked: 452)

    public static let syntaxError = FTPReplyCode(unchecked: 500)
    public static let syntaxErrorInParameters = FTPReplyCode(unchecked: 501)
    public static let commandNotImplemented = FTPReplyCode(unchecked: 502)
    public static let badSequenceOfCommands = FTPReplyCode(unchecked: 503)
    public static let commandNotImplementedForParameter = FTPReplyCode(unchecked: 504)
    public static let notLoggedIn = FTPReplyCode(unchecked: 530)
    public static let needAccountForStoring = FTPReplyCode(unchecked: 532)
    public static let fileUnavailable = FTPReplyCode(unchecked: 550)
    public static let pageTypeUnknown = FTPReplyCode(unchecked: 551)
    public static let exceededStorageAllocation = FTPReplyCode(unchecked: 552)
    public static let fileNameNotAllowed = FTPReplyCode(unchecked: 553)
}

extension FTPReplyCode: CustomStringConvertible {
    public var description: String { String(self.rawValue) }
}

extension FTPReplyCode: ExpressibleByIntegerLiteral {
    /// Create a reply code from an integer literal. Traps if the literal is not between 100 and 599.
    public init(integerLiteral value: Int) {
        precondition((100...599).contains(value), "invalid FTP reply code \(value)")
        self.rawValue = value
    }
}

/// A reply sent by an FTP server, possibly spanning multiple lines.
public struct FTPReply: Hashable, Sendable {
    /// The reply code.
    public var code: FTPReplyCode

    /// The text lines of the reply, with the reply code and separator removed from the first and last lines.
    ///
    /// A single-line reply has exactly one element. Always contains at least one element.
    public var lines: [String]

    /// Create a reply.
    ///
    /// - parameters:
    ///     - code: The reply code.
    ///     - lines: The text of the reply. An empty array is treated as a single empty line.
    public init(code: FTPReplyCode, lines: [String]) {
        self.code = code
        self.lines = lines.isEmpty ? [""] : lines
    }

    /// Create a single-line reply.
    public init(code: FTPReplyCode, _ text: String) {
        self.init(code: code, lines: [text])
    }

    /// The text of the reply, with lines joined by `\n`.
    public var text: String {
        self.lines.joined(separator: "\n")
    }
}

extension FTPReply: CustomStringConvertible {
    public var description: String {
        "\(self.code) \(self.text)"
    }
}

extension FTPReply {
    /// The pathname quoted in a `257` reply, such as `257 "/home/a ""b"" dir" is current directory`.
    ///
    /// Doubled quotes inside the pathname are unescaped, per RFC 959 appendix II.
    /// Returns `nil` if the reply is not `257` or contains no quoted pathname.
    public var pathname: String? {
        guard self.code == .pathnameCreated else { return nil }
        let text = self.lines[0]
        guard let open = text.firstIndex(of: "\"") else { return nil }
        var result = ""
        var index = text.index(after: open)
        while index < text.endIndex {
            let character = text[index]
            index = text.index(after: index)
            if character == "\"" {
                guard index < text.endIndex, text[index] == "\"" else { return result }
                index = text.index(after: index)
            }
            result.append(character)
        }
        // No closing quote.
        return nil
    }
}
