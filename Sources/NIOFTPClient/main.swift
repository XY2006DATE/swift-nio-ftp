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

// A small example FTP client built on NIOFTPAsync.
//
// Usage:
//   NIOFTPClient <host> <port> ls [path]
//   NIOFTPClient <host> <port> get <remote path>          (writes the file to stdout)
//   NIOFTPClient <host> <port> put <local path> <remote path>
//   NIOFTPClient <host> <port> rm <remote path>
//   NIOFTPClient <host> <port> mv <from> <to>
//   NIOFTPClient <host> <port> mkdir <path>
//
// The user name and password come from the FTP_USER and FTP_PASSWORD environment variables
// (default: anonymous login).
//
// FTPS: set FTP_TLS=explicit (AUTH TLS) or FTP_TLS=implicit. FTP_CA_FILE adds a PEM file of trusted
// CA certificates (instead of the system roots), and FTP_TLS_HOSTNAME sets the name to verify.

import Foundation
import NIOCore
import NIOFTP
import NIOFTPAsync
import NIOSSL

let arguments = CommandLine.arguments
guard arguments.count >= 4, let port = Int(arguments[2]) else {
    FileHandle.standardError.write(
        Data("Usage: \(arguments[0]) <host> <port> ls|get|put|rm|mv|mkdir [arguments...]\n".utf8)
    )
    exit(1)
}

let environment = ProcessInfo.processInfo.environment
var configuration = FTPClient.Configuration(
    host: arguments[1],
    port: port,
    username: environment["FTP_USER"] ?? "anonymous",
    password: environment["FTP_PASSWORD"] ?? "anonymous@"
)
if let mode = environment["FTP_TLS"] {
    var tlsConfiguration = TLSConfiguration.makeClientConfiguration()
    if let caFile = environment["FTP_CA_FILE"] {
        tlsConfiguration.trustRoots = .file(caFile)
    }
    configuration.tls = FTPClient.TLS(
        mode: mode == "implicit" ? .implicit : .explicit,
        configuration: tlsConfiguration,
        serverHostname: environment["FTP_TLS_HOSTNAME"]
    )
}
let operands = Array(arguments.dropFirst(4))

do {
    try await FTPClient.withConnection(to: configuration) { client in
        switch (arguments[3], operands.count) {
        case ("ls", 0...1):
            for entry in try await client.list(operands.first) {
                let size = entry.size.map { String($0) } ?? "-"
                let padded = size.padding(toLength: 12, withPad: " ", startingAt: 0)
                print("\(entry.isDirectory ? "d" : "-") \(padded) \(entry.modify ?? "-") \(entry.name)")
            }
        case ("get", 1):
            // Stream to stdout rather than buffering the whole file.
            try await client.download(operands[0]) { chunk in
                FileHandle.standardOutput.write(Data(chunk.readableBytesView))
            }
        case ("put", 2):
            let contents = try Data(contentsOf: URL(fileURLWithPath: operands[0]))
            try await client.upload(ByteBuffer(bytes: contents), to: operands[1])
            print("uploaded \(contents.count) bytes to \(operands[1])")
        case ("rm", 1):
            try await client.delete(operands[0])
        case ("mv", 2):
            try await client.rename(operands[0], to: operands[1])
        case ("mkdir", 1):
            print(try await client.makeDirectory(operands[0]) ?? operands[0])
        default:
            FileHandle.standardError.write(Data("unknown command or wrong number of arguments\n".utf8))
        }
    }
} catch {
    let message = (error as? NIOFTPError)?.reply.map(\.description) ?? "\(error)"
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(1)
}
