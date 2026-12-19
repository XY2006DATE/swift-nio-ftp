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

/// The representation type used for a transfer, as set by the `TYPE` command.
public enum FTPTransferType: Hashable, Sendable {
    /// ASCII (`TYPE A`).
    case ascii
    /// EBCDIC (`TYPE E`).
    case ebcdic
    /// Image, i.e. binary (`TYPE I`).
    case image
    /// Local byte size (`TYPE L n`).
    case local(byteSize: Int)

    internal var argument: String {
        switch self {
        case .ascii: return "A"
        case .ebcdic: return "E"
        case .image: return "I"
        case .local(let byteSize): return "L \(byteSize)"
        }
    }

    internal init?(argument: String) {
        let parts = argument.split(separator: " ", omittingEmptySubsequences: true)
        guard let first = parts.first?.uppercased() else { return nil }
        switch first {
        // A trailing format control (N, T, C) is accepted and ignored.
        case "A": self = .ascii
        case "E": self = .ebcdic
        case "I": self = .image
        case "L":
            guard parts.count == 2, let size = Int(parts[1]), size > 0 else { return nil }
            self = .local(byteSize: size)
        default: return nil
        }
    }
}

/// A command sent from an FTP client to an FTP server.
///
/// This covers the commands of RFC 959 and the common extensions of RFC 2228 (security),
/// RFC 2389 (FEAT/OPTS), RFC 2428 (EPRT/EPSV) and RFC 3659 (SIZE/MDTM/REST/MLST/MLSD).
/// Any other command is represented by ``FTPCommand/other(verb:arguments:)``.
public enum FTPCommand: Hashable, Sendable {
    // Access control
    case user(String)
    case pass(String)
    case acct(String)
    case cwd(String)
    case cdup
    case rein
    case quit

    // Transfer parameters
    case port(FTPHostPort)
    case pasv
    case eprt(FTPHostPort)
    case epsv
    case type(FTPTransferType)
    case mode(String)
    case stru(String)

    // Service commands
    case retr(String)
    case stor(String)
    case stou
    case appe(String)
    case allo(Int)
    case rest(UInt64)
    case rnfr(String)
    case rnto(String)
    case abor
    case dele(String)
    case rmd(String)
    case mkd(String)
    case pwd
    case list(String?)
    case nlst(String?)
    case site(String)
    case syst
    case stat(String?)
    case help(String?)
    case noop

    // Extensions
    case feat
    case opts(String)
    case size(String)
    case mdtm(String)
    case mlst(String?)
    case mlsd(String?)
    case auth(String)
    case pbsz(Int)
    case prot(String)

    /// A command not otherwise known to NIOFTP.
    case other(verb: String, arguments: String?)

    /// The verb of this command, upper-cased, e.g. `"RETR"`.
    public var verb: String {
        switch self {
        case .user: return "USER"
        case .pass: return "PASS"
        case .acct: return "ACCT"
        case .cwd: return "CWD"
        case .cdup: return "CDUP"
        case .rein: return "REIN"
        case .quit: return "QUIT"
        case .port: return "PORT"
        case .pasv: return "PASV"
        case .eprt: return "EPRT"
        case .epsv: return "EPSV"
        case .type: return "TYPE"
        case .mode: return "MODE"
        case .stru: return "STRU"
        case .retr: return "RETR"
        case .stor: return "STOR"
        case .stou: return "STOU"
        case .appe: return "APPE"
        case .allo: return "ALLO"
        case .rest: return "REST"
        case .rnfr: return "RNFR"
        case .rnto: return "RNTO"
        case .abor: return "ABOR"
        case .dele: return "DELE"
        case .rmd: return "RMD"
        case .mkd: return "MKD"
        case .pwd: return "PWD"
        case .list: return "LIST"
        case .nlst: return "NLST"
        case .site: return "SITE"
        case .syst: return "SYST"
        case .stat: return "STAT"
        case .help: return "HELP"
        case .noop: return "NOOP"
        case .feat: return "FEAT"
        case .opts: return "OPTS"
        case .size: return "SIZE"
        case .mdtm: return "MDTM"
        case .mlst: return "MLST"
        case .mlsd: return "MLSD"
        case .auth: return "AUTH"
        case .pbsz: return "PBSZ"
        case .prot: return "PROT"
        case .other(let verb, _): return verb.uppercased()
        }
    }

    /// The argument string of this command, if any.
    public var arguments: String? {
        switch self {
        case .user(let s), .pass(let s), .acct(let s), .cwd(let s), .mode(let s), .stru(let s),
            .retr(let s), .stor(let s), .appe(let s), .rnfr(let s), .rnto(let s), .dele(let s),
            .rmd(let s), .mkd(let s), .site(let s), .opts(let s), .size(let s), .mdtm(let s),
            .auth(let s), .prot(let s):
            return s
        case .list(let s), .nlst(let s), .stat(let s), .help(let s), .mlst(let s), .mlsd(let s):
            return s
        case .other(_, let s):
            return s
        case .port(let hostPort):
            return hostPort.portArgument
        case .eprt(let hostPort):
            return hostPort.eprtArgument
        case .type(let type):
            return type.argument
        case .allo(let n), .pbsz(let n):
            return String(n)
        case .rest(let n):
            return String(n)
        case .cdup, .rein, .quit, .pasv, .epsv, .stou, .abor, .pwd, .syst, .noop, .feat:
            return nil
        }
    }

    /// Whether this command opens a data connection, and so is expected to produce a
    /// preliminary (1xx) reply before its final reply.
    public var usesDataConnection: Bool {
        switch self {
        case .retr, .stor, .stou, .appe, .list, .nlst, .mlsd:
            return true
        default:
            return false
        }
    }

    /// The command line as sent on the wire, without the trailing CRLF.
    public var line: String {
        if let arguments = self.arguments {
            return "\(self.verb) \(arguments)"
        }
        return self.verb
    }

    /// Parse a command line, without the trailing CRLF.
    ///
    /// Verbs are matched case-insensitively. Unknown verbs produce ``FTPCommand/other(verb:arguments:)``.
    /// Known verbs with invalid arguments throw ``NIOFTPError/ErrorType/invalidCommand``.
    public init(parsing line: String) throws {
        let (verb, arguments) = Self.split(line)
        guard !verb.isEmpty, verb.allSatisfy({ $0.isASCII && $0.isLetter }) else {
            throw NIOFTPError.invalidCommand(reason: "invalid verb in \(line.debugDescription)")
        }

        func required() throws -> String {
            guard let arguments, !arguments.isEmpty else {
                throw NIOFTPError.invalidCommand(reason: "\(verb) requires an argument")
            }
            return arguments
        }

        func none() throws {
            guard arguments == nil || arguments!.isEmpty else {
                throw NIOFTPError.invalidCommand(reason: "\(verb) takes no argument")
            }
        }

        func integer() throws -> Int {
            guard let value = Int(try required()), value >= 0 else {
                throw NIOFTPError.invalidCommand(reason: "\(verb) requires a non-negative integer")
            }
            return value
        }

        let optional = (arguments?.isEmpty ?? true) ? nil : arguments

        switch verb {
        case "USER": self = .user(try required())
        // An empty password is legal.
        case "PASS": self = .pass(arguments ?? "")
        case "ACCT": self = .acct(try required())
        case "CWD", "XCWD": self = .cwd(try required())
        case "CDUP", "XCUP": try none(); self = .cdup
        case "REIN": try none(); self = .rein
        case "QUIT": try none(); self = .quit
        case "PORT":
            guard let hostPort = try? FTPHostPort(portArgument: try required()) else {
                throw NIOFTPError.invalidCommand(reason: "invalid PORT argument")
            }
            self = .port(hostPort)
        case "PASV": try none(); self = .pasv
        case "EPRT":
            guard let hostPort = try? FTPHostPort(eprtArgument: try required()) else {
                throw NIOFTPError.invalidCommand(reason: "invalid EPRT argument")
            }
            self = .eprt(hostPort)
        // "EPSV ALL" and "EPSV <proto>" are accepted, but the argument is dropped.
        case "EPSV": self = .epsv
        case "TYPE":
            guard let type = FTPTransferType(argument: try required()) else {
                throw NIOFTPError.invalidCommand(reason: "unknown TYPE \(arguments ?? "")")
            }
            self = .type(type)
        case "MODE": self = .mode(try required())
        case "STRU": self = .stru(try required())
        case "RETR": self = .retr(try required())
        case "STOR": self = .stor(try required())
        case "STOU": self = .stou
        case "APPE": self = .appe(try required())
        case "ALLO": self = .allo(try integer())
        case "REST":
            guard let offset = UInt64(try required()) else {
                throw NIOFTPError.invalidCommand(reason: "REST requires a non-negative integer")
            }
            self = .rest(offset)
        case "RNFR": self = .rnfr(try required())
        case "RNTO": self = .rnto(try required())
        case "ABOR": try none(); self = .abor
        case "DELE": self = .dele(try required())
        case "RMD", "XRMD": self = .rmd(try required())
        case "MKD", "XMKD": self = .mkd(try required())
        case "PWD", "XPWD": try none(); self = .pwd
        case "LIST": self = .list(optional)
        case "NLST": self = .nlst(optional)
        case "SITE": self = .site(try required())
        case "SYST": try none(); self = .syst
        case "STAT": self = .stat(optional)
        case "HELP": self = .help(optional)
        case "NOOP": try none(); self = .noop
        case "FEAT": try none(); self = .feat
        case "OPTS": self = .opts(try required())
        case "SIZE": self = .size(try required())
        case "MDTM": self = .mdtm(try required())
        case "MLST": self = .mlst(optional)
        case "MLSD": self = .mlsd(optional)
        case "AUTH": self = .auth(try required())
        case "PBSZ": self = .pbsz(try integer())
        case "PROT": self = .prot(try required())
        default: self = .other(verb: verb, arguments: optional)
        }
    }

    private static func split(_ line: String) -> (verb: String, arguments: String?) {
        guard let space = line.firstIndex(of: " ") else {
            return (line.uppercased(), nil)
        }
        let verb = line[..<space].uppercased()
        let arguments = String(line[line.index(after: space)...])
        return (verb, arguments)
    }
}

extension FTPCommand: CustomStringConvertible {
    /// A description of the command, with the password of `PASS` redacted.
    public var description: String {
        if case .pass = self {
            return "PASS ****"
        }
        return self.line
    }
}
