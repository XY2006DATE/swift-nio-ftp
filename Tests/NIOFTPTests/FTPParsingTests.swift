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
import XCTest

@testable import NIOFTP

final class FTPReplyParserTests: XCTestCase {
    private func parse(_ chunks: [String], limits: FTPParserLimits = .init()) throws -> [FTPReply] {
        var parser = FTPReplyParser(limits: limits)
        var replies: [FTPReply] = []
        for chunk in chunks {
            var buffer = ByteBuffer(string: chunk)
            parser.append(bytes: &buffer)
            while let reply = try parser.nextReply() {
                replies.append(reply)
            }
        }
        return replies
    }

    func testSingleLine() throws {
        XCTAssertEqual(try parse(["220 Welcome\r\n"]), [FTPReply(code: .serviceReady, "Welcome")])
    }

    func testCodeOnlyAndBareLF() throws {
        XCTAssertEqual(
            try parse(["200\n", "230 ok\n"]),
            [FTPReply(code: .commandOK, ""), FTPReply(code: .userLoggedIn, "ok")]
        )
    }

    func testFragmented() throws {
        XCTAssertEqual(try parse(["2", "27 Entering", " Passive Mode\r", "\n"]).map(\.text), ["Entering Passive Mode"])
    }

    func testMultiLine() throws {
        let replies = try parse(["211-Features:\r\n MDTM\r\n SIZE\r\n211 End\r\n"])
        XCTAssertEqual(replies, [FTPReply(code: .systemStatus, lines: ["Features:", " MDTM", " SIZE", "End"])])
    }

    func testMultiLineWithPrefixedIntermediateLinesAndOtherCodes() throws {
        // Intermediate lines may carry the same code with "-", or look like other codes.
        let replies = try parse(["230-Hello\r\n230-Line two\r\n123 not the end\r\n230 Done\r\n200 Next\r\n"])
        XCTAssertEqual(
            replies,
            [
                FTPReply(code: .userLoggedIn, lines: ["Hello", "Line two", "123 not the end", "Done"]),
                FTPReply(code: .commandOK, "Next"),
            ]
        )
    }

    func testInvalidReply() {
        XCTAssertThrowsError(try parse(["hello\r\n"])) { error in
            XCTAssertEqual((error as? NIOFTPError)?.type, .invalidReply)
        }
        XCTAssertThrowsError(try parse(["099 too small\r\n"]))
        XCTAssertThrowsError(try parse(["200x\r\n"]))
    }

    func testLineTooLong() {
        XCTAssertThrowsError(try parse([String(repeating: "a", count: 100)], limits: .init(maximumLineLength: 50))) {
            XCTAssertEqual(($0 as? NIOFTPError)?.type, .lineTooLong)
        }
    }

    func testTooManyLines() {
        let input = "211-start\r\n" + String(repeating: " x\r\n", count: 10)
        XCTAssertThrowsError(try parse([input], limits: .init(maximumReplyLines: 5))) {
            XCTAssertEqual(($0 as? NIOFTPError)?.type, .invalidReply)
        }
    }
}

final class FTPCommandTests: XCTestCase {
    func testRoundTrip() throws {
        let commands: [FTPCommand] = [
            .user("alice"), .pass("secret"), .cwd("/a dir"), .cdup, .quit, .pasv, .epsv,
            .port(FTPHostPort(host: "192.168.1.2", port: 5001)),
            .eprt(FTPHostPort(host: "::1", port: 6000)),
            .type(.image), .type(.ascii), .type(.local(byteSize: 8)),
            .retr("file.bin"), .stor("up.bin"), .appe("log"), .rest(1024), .rnfr("a"), .rnto("b"),
            .abor, .dele("x"), .rmd("d"), .mkd("d"), .pwd, .list(nil), .list("sub"), .nlst(nil),
            .site("CHMOD 644 x"), .syst, .stat(nil), .help("RETR"), .noop, .feat, .opts("UTF8 ON"),
            .size("f"), .mdtm("f"), .mlst(nil), .mlsd("d"), .auth("TLS"), .pbsz(0), .prot("P"),
            .other(verb: "XYZW", arguments: "1 2"), .allo(100), .mode("S"), .stru("F"), .stou,
        ]
        for command in commands {
            XCTAssertEqual(try FTPCommand(parsing: command.line), command, command.line)
        }
    }

    func testParsingIsCaseInsensitiveAndKnowsAliases() throws {
        XCTAssertEqual(try FTPCommand(parsing: "retr Foo.TXT"), .retr("Foo.TXT"))
        XCTAssertEqual(try FTPCommand(parsing: "XPWD"), .pwd)
        XCTAssertEqual(try FTPCommand(parsing: "XMKD new"), .mkd("new"))
        XCTAssertEqual(try FTPCommand(parsing: "type i"), .type(.image))
        XCTAssertEqual(try FTPCommand(parsing: "TYPE A N"), .type(.ascii))
        XCTAssertEqual(try FTPCommand(parsing: "EPSV ALL"), .epsv)
    }

    func testArgumentsPreserveSpaces() throws {
        XCTAssertEqual(try FTPCommand(parsing: "STOR  leading space.txt"), .stor(" leading space.txt"))
    }

    func testEmptyPasswordAllowed() throws {
        XCTAssertEqual(try FTPCommand(parsing: "PASS"), .pass(""))
    }

    func testInvalidCommands() {
        for line in ["RETR", "CDUP x", "PORT 1,2,3", "EPRT |9|x|1|", "TYPE Q", "REST -1", "1234", "", "PBSZ x"] {
            XCTAssertThrowsError(try FTPCommand(parsing: line), line) {
                XCTAssertEqual(($0 as? NIOFTPError)?.type, .invalidCommand, line)
            }
        }
    }

    func testDescriptionRedactsPassword() {
        XCTAssertEqual(FTPCommand.pass("hunter2").description, "PASS ****")
        XCTAssertEqual(FTPCommand.user("bob").description, "USER bob")
    }

    func testSerializationRejectsCRLFInjection() {
        var buffer = ByteBuffer()
        XCTAssertThrowsError(try buffer.writeFTPCommand(.retr("a\r\nDELE b")))
        XCTAssertEqual(buffer.readableBytes, 0)
    }
}

final class FTPHostPortTests: XCTestCase {
    func testPORT() throws {
        let hostPort = try FTPHostPort(portArgument: "10,0,0,1,19,137")
        XCTAssertEqual(hostPort, FTPHostPort(host: "10.0.0.1", port: 19 * 256 + 137))
        XCTAssertEqual(hostPort.portArgument, "10,0,0,1,19,137")
        XCTAssertThrowsError(try FTPHostPort(portArgument: "10,0,0,1,300,1"))
        XCTAssertThrowsError(try FTPHostPort(portArgument: "10,0,0,1,1"))
        XCTAssertThrowsError(try FTPHostPort(portArgument: "10,0,0,,1,1"))
    }

    func testPASVReply() throws {
        let formats = [
            "Entering Passive Mode (127,0,0,1,4,1).",
            "Entering Passive Mode 127,0,0,1,4,1",
            "=127,0,0,1,4,1",
        ]
        for text in formats {
            XCTAssertEqual(
                try FTPHostPort(passiveReply: FTPReply(code: .enteringPassiveMode, text)),
                FTPHostPort(host: "127.0.0.1", port: 1025),
                text
            )
        }
        XCTAssertThrowsError(try FTPHostPort(passiveReply: FTPReply(code: .commandOK, "(127,0,0,1,4,1)")))
        XCTAssertThrowsError(try FTPHostPort(passiveReply: FTPReply(code: .enteringPassiveMode, "no numbers")))
    }

    func testEPSVReply() throws {
        let reply = FTPReply.enteringExtendedPassiveMode(port: 6446)
        XCTAssertEqual(try FTPHostPort(extendedPassiveReply: reply).port, 6446)
        XCTAssertEqual(
            try FTPHostPort(extendedPassiveReply: FTPReply(code: .enteringExtendedPassiveMode, "ok (!!!80!)")).port,
            80
        )
        XCTAssertThrowsError(
            try FTPHostPort(extendedPassiveReply: FTPReply(code: .enteringExtendedPassiveMode, "(|1|h|80|)"))
        )
    }

    func testEPRT() throws {
        XCTAssertEqual(try FTPHostPort(eprtArgument: "|1|132.235.1.2|6275|"), FTPHostPort(host: "132.235.1.2", port: 6275))
        XCTAssertEqual(try FTPHostPort(eprtArgument: "|2|1080::8:800:200C:417A|5282|").host, "1080::8:800:200C:417A")
        XCTAssertThrowsError(try FTPHostPort(eprtArgument: "|1|::1|5282|"))
        XCTAssertThrowsError(try FTPHostPort(eprtArgument: "|3|1.2.3.4|5282|"))
        XCTAssertThrowsError(try FTPHostPort(eprtArgument: "|1|1.2.3.4|0|"))
    }
}

final class FTPFactsTests: XCTestCase {
    func testParseListing() throws {
        let listing = """
            type=cdir;modify=20260101000000; .\r
            type=file;size=1024;modify=20260102030405;UNIX.mode=0644; my file; v2.txt\r
            Type=DIR; sub\r

            """
        let entries = try FTPFacts.parseListing(listing)
        XCTAssertEqual(entries.map(\.name), [".", "my file; v2.txt", "sub"])
        XCTAssertTrue(entries[0].isDirectory)
        XCTAssertEqual(entries[1].size, 1024)
        XCTAssertEqual(entries[1].modify, "20260102030405")
        XCTAssertEqual(entries[1].facts["unix.mode"], "0644")
        XCTAssertTrue(entries[2].isDirectory)
    }

    func testInvalidFacts() {
        XCTAssertThrowsError(try FTPFacts(parsing: "type=file;size=1"))
        XCTAssertThrowsError(try FTPFacts(parsing: "typefile; name"))
    }
}

final class FTPReplyPathnameTests: XCTestCase {
    func testPathname() {
        XCTAssertEqual(FTPReply(code: .pathnameCreated, "\"/usr/dm\" is current directory.").pathname, "/usr/dm")
        XCTAssertEqual(FTPReply(code: .pathnameCreated, "\"/a \"\"b\"\"\" created").pathname, "/a \"b\"")
        XCTAssertNil(FTPReply(code: .pathnameCreated, "no quotes").pathname)
        XCTAssertNil(FTPReply(code: .pathnameCreated, "\"unterminated").pathname)
        XCTAssertNil(FTPReply(code: .commandOK, "\"/x\"").pathname)
    }
}
