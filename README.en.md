# swift-nio-ftp

[简体中文](README.md) · **English** · [日本語](README.ja.md) · [한국어](README.ko.md) · [Русский](README.ru.md) · [हिन्दी](README.hi.md)

[EasyConnection Protocols](https://github.com/XY2006DATE/EasyConnection-Protocols)

An FTP and FTPS implementation built on [SwiftNIO](https://github.com/apple/swift-nio), structured after [swift-nio-ssh](https://github.com/apple/swift-nio-ssh).

> `swift-nio-ftp` is an independent community project with no affiliation to Apple or the SwiftNIO project.

- **`NIOFTP`** · Depends only on `NIOCore`. Provides protocol parsing, serialization, state machines and `ChannelHandler` implementations. The caller opens the connection.
- **`NIOFTPAsync`** · Provides `FTPClient`, a high-level async/await client built on `NIOFTP`, `NIOPosix` and `NIOSSL`. It handles connections, login, passive data transfers and FTPS.

## Install with Swift Package Manager

Requires Swift tools 6.1 or later. Minimum OS versions are iOS 13, macOS 10.15, tvOS 13 and watchOS 6. Add the following dependencies to `Package.swift`. The examples use `ByteBuffer` from `NIOCore`.

```swift
// Package dependencies
.package(url: "https://github.com/XY2006DATE/swift-nio-ftp.git", from: "0.1.1"),
.package(url: "https://github.com/apple/swift-nio.git", from: "2.81.0"),

// Target dependencies
.product(name: "NIOFTPAsync", package: "swift-nio-ftp"),
.product(name: "NIOCore", package: "swift-nio"),
```

For the low-level example below, also add `NIOFTP` from `swift-nio-ftp` and `NIOPosix` from `swift-nio` to your target.

## Getting started with FTPClient

`withConnection` logs in and closes the connection when the closure returns or throws. The default is plain FTP. For FTPS, configure `tls` before connecting as shown in the next section.

```swift
import NIOCore
import NIOFTPAsync

let config = FTPClient.Configuration(host: "ftp.example.com", username: "alice", password: "secret")

try await FTPClient.withConnection(to: config) { client in
    for entry in try await client.list() {  // MLSD
        print(entry.isDirectory ? "d" : "-", entry.size ?? 0, entry.name)
    }

    let readme = try await client.download("readme.txt")  // Buffer in memory, up to 64 MiB by default.
    print(readme.readableBytes)
    try await client.download("big.iso") { chunk in
        // Process one chunk at a time. The next read waits for this callback to return, providing backpressure.
        print(chunk.readableBytes)
    }

    try await client.upload(ByteBuffer(string: "hi"), to: "hello.txt")
    try await client.upload(to: "log.txt", append: true) { writer in
        // Stream additional data to the end of the file.
        try await writer.write(ByteBuffer(string: "line\n"))
    }

    try await client.makeDirectory("backup")
    try await client.rename("hello.txt", to: "backup/hello.txt")
    print(try await client.size(of: "backup/hello.txt"))
}
```

- High-level operations throw `NIOFTPError` of type `.negativeReply` when the server rejects a command. Inspect `error.reply` for the server’s reply.
- Multiple tasks can call one `FTPClient` concurrently. Operations run in order because a control connection supports one transfer at a time. Use multiple clients for parallel transfers.
- The client tries `EPSV` first and falls back to `PASV`. By default, it ignores the IP in the `PASV` reply and uses the control connection’s peer address to prevent redirection to another host. Set `trustPassiveModeAddress = true` only if you trust the advertised address.
- Other methods include `currentDirectory`, `changeDirectory`, `removeDirectory`, `delete`, `modificationTime`, `features`, `listNames` (`NLST`) and `rawList` (`LIST`). If the server supports `REST`, use `download(_:offset:chunkHandler:)` to resume at a byte offset.
- For commands that require no data connection, `send(_:)` returns the final reply without checking its status code.

## FTPS (FTP over TLS, RFC 4217)

```swift
import NIOFTPAsync

var config = FTPClient.Configuration(host: "ftp.example.com", username: "alice", password: "secret")

// Explicit mode connects on port 21 by default and upgrades with AUTH TLS before login.
config.tls = FTPClient.TLS(mode: .explicit)

// Implicit mode starts TLS immediately. Replace the line above with these two lines.
// config.tls = FTPClient.TLS(mode: .implicit)
// config.port = 990
```

- Server certificates are verified against the system’s trusted roots by default. For a self-signed certificate or a private CA, configure `TLSConfiguration.trustRoots`.
- The verification name defaults to `host`. If `host` is an IP address, the client omits SNI and the certificate must contain that IP. Use `serverHostname` to override the name.
- `PROT P` encrypts data connections by default. With `protectDataConnections: false`, `PROT C` protects only the control connection, including commands and passwords. File contents travel in cleartext.
- If the server rejects `AUTH TLS`, the certificate is untrusted or the hostname does not match, `connect` throws without falling back to plain FTP.
- **Session reuse** · The `swift-nio-ssl` API used by this client cannot reuse the control connection’s TLS session on data connections. Servers that require reuse reject transfers. Examples include vsftpd with `require_ssl_reuse=YES` and ProFTPD without `NoSessionReuseRequired`. Transfers require a server configuration that allows new TLS sessions.

Enable FTPS on the example server with `--cert` and `--key`. Add `--implicit` for implicit mode. On the example client, `FTP_TLS=explicit|implicit` selects the mode, `FTP_CA_FILE` specifies a PEM file of trusted CA certificates and `FTP_TLS_HOSTNAME` sets the hostname to verify.

```bash
swift run NIOFTPServer /path/to/dir 2121 127.0.0.1 --cert server.pem --key server.key
```

```bash
FTP_TLS=explicit FTP_CA_FILE=ca.pem FTP_TLS_HOSTNAME=localhost swift run NIOFTPClient 127.0.0.1 2121 ls
```

## Low-level API (NIOFTP)

| Component | Purpose |
| --- | --- |
| `FTPCommand` | Parses and serializes RFC 959 commands and common extensions from RFCs 2228, 2389, 2428 and 3659, including EPSV, EPRT, MLSD, SIZE, MDTM, FEAT and AUTH. |
| `FTPReply` / `FTPReplyCode` | Represents single-line and multiline replies and classifies reply codes. |
| `FTPReplyParser` / `FTPCommandParser` | Parses replies and commands incrementally with limits on line length and line count. |
| `FTPHostPort` | Parses and formats addresses or ports for PORT, PASV (227), EPRT and EPSV (229). |
| `NIOFTPClientHandler` | Waits for the greeting, sends queued commands in order, pairs preliminary 1xx replies with final replies and sends `ABOR` immediately. |
| `NIOFTPServerCodec` | Decodes bytes into `FTPCommand` and encodes `FTPReply` into bytes on the server. |
| `FTPDataCollector` | Collects data in stream mode until the peer closes the data connection. |
| `FTPFacts` | Parses MLSD and MLST entries. |
| `NIOFTPError` | Provides an extensible error type modeled on `NIOSSHError`. |
| `FTPClient` (`NIOFTPAsync`) | Provides a high-level async/await client. |

Outgoing commands and replies containing CR or LF are rejected to prevent command injection. The `description` of `PASS` hides the password.

The following example uses `NIOFTPClientHandler` directly to obtain the passive data port.

```swift
import NIOCore
import NIOFTP
import NIOPosix

let loop = MultiThreadedEventLoopGroup.singleton.next()
let (channel, greeting) = try await ClientBootstrap(group: loop)
    .connect(host: "ftp.example.com", port: 21) { channel in
        channel.eventLoop.makeCompletedFuture {
            let promise = channel.eventLoop.makePromise(of: FTPReply.self)
            do {
                try channel.pipeline.syncOperations.addHandler(NIOFTPClientHandler(greetingPromise: promise))
            } catch {
                promise.fail(error)
                throw error
            }
            return (channel, promise.futureResult)
        }
    }

defer { channel.close(promise: nil) }
_ = try await greeting.get()
let user = try await channel.sendFTPCommand(.user("anonymous")).get().requirePositive()
if user.code == .userNameOKNeedPassword {
    try await channel.sendFTPCommand(.pass("guest")).get().requirePositive()
}
let epsv = try await channel.sendFTPCommand(.epsv).get().requirePositive()
let dataPort = try FTPHostPort(extendedPassiveReply: epsv).port
print(dataPort)
```

The low-level API treats 4xx and 5xx responses as valid protocol replies, so the future succeeds. Call `requirePositive()` to throw on these replies.

For a complete passive transfer example, see [`Sources/NIOFTPClient/main.swift`](Sources/NIOFTPClient/main.swift).

## Example programs

```bash
swift run NIOFTPServer /path/to/dir 2121
```

```bash
swift run NIOFTPClient 127.0.0.1 2121 ls
```

```bash
swift run NIOFTPClient 127.0.0.1 2121 put local.txt remote.txt
```

The example client uses `FTPClient` and also supports `get`, `rm`, `mv` and `mkdir`. It logs in anonymously by default. Set `FTP_USER` and `FTP_PASSWORD` to supply credentials.

**Use the example server only for local demos and tests.** It accepts any username and password, supports passive mode only and performs blocking file I/O on the event loop.

## Features not yet implemented

- TLS session reuse for FTPS data connections (see the `swift-nio-ssl` limitation above)
- Helpers for active-mode data connections (PORT/EPRT)
- Connection pooling and automatic reconnection in `FTPClient`
