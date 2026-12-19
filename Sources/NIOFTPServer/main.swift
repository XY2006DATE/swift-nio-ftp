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

// A small example FTP server built on NIOFTP. It serves one directory, accepts any user name and
// password, and supports passive mode only. It does blocking file I/O on the event loop, which is
// fine for a demo and wrong for production.
//
// Usage: NIOFTPServer <root directory> [port] [host] [--cert cert.pem --key key.pem [--implicit]]
//
// With --cert and --key the server offers explicit FTPS (AUTH TLS). With --implicit as well,
// every connection starts with TLS instead (implicit FTPS, conventionally port 990).

import Foundation
import NIOCore
import NIOFTP
import NIOPosix
import NIOSSL

var positional: [String] = []
var certificatePath: String?
var keyPath: String?
var implicitFlag = false
var argumentIterator = CommandLine.arguments.dropFirst().makeIterator()
while let argument = argumentIterator.next() {
    switch argument {
    case "--cert": certificatePath = argumentIterator.next()
    case "--key": keyPath = argumentIterator.next()
    case "--implicit": implicitFlag = true
    default: positional.append(argument)
    }
}

guard !positional.isEmpty, (certificatePath == nil) == (keyPath == nil), certificatePath != nil || !implicitFlag else {
    print("Usage: NIOFTPServer <root directory> [port] [host] [--cert cert.pem --key key.pem [--implicit]]")
    exit(1)
}
let implicitTLS = implicitFlag
let root = URL(fileURLWithPath: positional[0], isDirectory: true).standardizedFileURL
let port = positional.count >= 2 ? Int(positional[1]) ?? 2121 : 2121
let host = positional.count >= 3 ? positional[2] : "127.0.0.1"

let tlsContext: NIOSSLContext? = try certificatePath.map { certificatePath in
    let configuration = TLSConfiguration.makeServerConfiguration(
        certificateChain: try NIOSSLCertificate.fromPEMFile(certificatePath).map { .certificate($0) },
        privateKey: .privateKey(try NIOSSLPrivateKey(file: keyPath!, format: .pem))
    )
    return try NIOSSLContext(configuration: configuration)
}

let group = MultiThreadedEventLoopGroup.singleton
let server = try await ServerBootstrap(group: group)
    .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
    .childChannelInitializer { channel in
        channel.eventLoop.makeCompletedFuture {
            if implicitTLS, let tlsContext {
                try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: tlsContext))
            }
            try channel.pipeline.syncOperations.addHandlers([
                NIOFTPServerCodec(),
                FTPSessionHandler(root: root, tls: tlsContext, implicitTLS: implicitTLS),
            ])
        }
    }
    .bind(host: host, port: port)
    .get()

let mode = tlsContext == nil ? "plain FTP" : implicitTLS ? "implicit FTPS" : "FTP with AUTH TLS"
print("NIOFTPServer serving \(root.path) on \(server.localAddress!) (\(mode))")
try await server.closeFuture.get()
