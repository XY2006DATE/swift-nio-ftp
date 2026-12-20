# swift-nio-ftp

**简体中文** · [English](README.en.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Русский](README.ru.md) · [हिन्दी](README.hi.md)

[EasyConnection Protocols](https://github.com/XY2006DATE/EasyConnection-Protocols)

基于 [SwiftNIO](https://github.com/apple/swift-nio) 的 FTP 和 FTPS 实现，结构参考 [swift-nio-ssh](https://github.com/apple/swift-nio-ssh)。

> `swift-nio-ftp` 是独立开发的社区项目，与 Apple 和 SwiftNIO 官方项目没有隶属关系。

- **`NIOFTP`** · 只依赖 `NIOCore`，提供协议解析、序列化、状态机和 `ChannelHandler`。连接由调用方建立。
- **`NIOFTPAsync`** · 基于 `NIOFTP`、`NIOPosix` 和 `NIOSSL` 提供高层 async/await 客户端 `FTPClient`，负责建立连接、登录、被动模式数据传输和 FTPS。

## 通过 Swift Package Manager 安装

需要 Swift 工具 6.1 或更高版本。最低系统版本为 iOS 13、macOS 10.15、tvOS 13 和 watchOS 6。在 `Package.swift` 中添加以下依赖，示例中的 `ByteBuffer` 来自 `NIOCore`。

```swift
// Package 的 dependencies 数组
.package(url: "https://github.com/XY2006DATE/swift-nio-ftp.git", from: "0.1.1"),
.package(url: "https://github.com/apple/swift-nio.git", from: "2.81.0"),

// target 的 dependencies 数组
.product(name: "NIOFTPAsync", package: "swift-nio-ftp"),
.product(name: "NIOCore", package: "swift-nio"),
```

使用下方的底层示例时，还需要将 `swift-nio-ftp` 的 `NIOFTP` 和 `swift-nio` 的 `NIOPosix` 添加到 target 的依赖中。

## 快速上手（FTPClient）

`withConnection` 负责登录，并在闭包结束或抛错时关闭连接。默认配置使用明文 FTP。要启用 FTPS，请在连接前按下一节设置 `tls`。

```swift
import NIOCore
import NIOFTPAsync

let config = FTPClient.Configuration(host: "ftp.example.com", username: "alice", password: "secret")

try await FTPClient.withConnection(to: config) { client in
    for entry in try await client.list() {  // MLSD
        print(entry.isDirectory ? "d" : "-", entry.size ?? 0, entry.name)
    }

    let readme = try await client.download("readme.txt")  // 读入内存，默认上限为 64 MiB
    print(readme.readableBytes)
    try await client.download("big.iso") { chunk in
        // 逐块处理。当前回调返回后再读取下一块，以实现背压。
        print(chunk.readableBytes)
    }

    try await client.upload(ByteBuffer(string: "hi"), to: "hello.txt")
    try await client.upload(to: "log.txt", append: true) { writer in
        // 以流式方式追加数据。
        try await writer.write(ByteBuffer(string: "line\n"))
    }

    try await client.makeDirectory("backup")
    try await client.rename("hello.txt", to: "backup/hello.txt")
    print(try await client.size(of: "backup/hello.txt"))
}
```

- 高层操作遇到服务器的否定回复时会抛出类型为 `.negativeReply` 的 `NIOFTPError`。通过 `error.reply` 可查看服务器回复。
- 多个任务可以并发调用同一个 `FTPClient`。由于一条控制连接同一时间只能进行一次传输，操作会排队执行。如需并行传输，请使用多个客户端。
- 优先使用 `EPSV`，不支持时改用 `PASV`。默认忽略 `PASV` 回复中的 IP，使用控制连接对端的地址，防止服务器将数据连接引向其他主机。只有在信任该地址时才设置 `trustPassiveModeAddress = true`。
- 其他方法包括 `currentDirectory`、`changeDirectory`、`removeDirectory`、`delete`、`modificationTime`、`features`、`listNames`（`NLST`）和 `rawList`（`LIST`）。服务器支持 `REST` 时，可用 `download(_:offset:chunkHandler:)` 从指定字节偏移量续传。
- 对于无须建立数据连接的命令，可用 `send(_:)` 直接获取最终回复。该方法不检查回复码。

## FTPS（FTP over TLS，RFC 4217）

```swift
import NIOFTPAsync

var config = FTPClient.Configuration(host: "ftp.example.com", username: "alice", password: "secret")

// 显式模式先连接默认端口 21，登录前用 AUTH TLS 升级连接。
config.tls = FTPClient.TLS(mode: .explicit)

// 隐式模式一连接就启用 TLS。改用此模式时，请用下面两行替换上一行。
// config.tls = FTPClient.TLS(mode: .implicit)
// config.port = 990
```

- 默认使用系统根证书验证服务器。自签名证书或私有 CA 可通过 `TLSConfiguration.trustRoots` 配置信任根。
- 验证名称默认取自 `host`。如果 `host` 是 IP 地址，客户端不发送 SNI，服务器证书必须包含该 IP。可用 `serverHostname` 指定其他验证名称。
- 默认使用 `PROT P` 加密数据连接。设置 `protectDataConnections: false` 后使用 `PROT C`，仅控制连接中的命令和密码受保护，文件内容以明文传输。
- 服务器拒绝 `AUTH TLS`、证书不受信任或主机名不匹配时，`connect` 会抛错，不会退回明文 FTP。
- **会话复用限制** · 本客户端使用的 `swift-nio-ssl` API 无法在数据连接上复用控制连接的 TLS 会话。强制复用的服务器会拒绝数据传输，例如启用 `require_ssl_reuse=YES` 的 vsftpd 或未设置 `NoSessionReuseRequired` 的 ProFTPD。传输需要使用允许新建 TLS 会话的服务端配置。

示例服务器通过 `--cert` 和 `--key` 启用 FTPS，添加 `--implicit` 即可使用隐式模式。示例客户端通过 `FTP_TLS=explicit|implicit` 选择模式，`FTP_CA_FILE` 指定可信 CA 的 PEM 文件，`FTP_TLS_HOSTNAME` 指定要验证的主机名。

```bash
swift run NIOFTPServer /path/to/dir 2121 127.0.0.1 --cert server.pem --key server.key
```

```bash
FTP_TLS=explicit FTP_CA_FILE=ca.pem FTP_TLS_HOSTNAME=localhost swift run NIOFTPClient 127.0.0.1 2121 ls
```

## 底层 API（NIOFTP）

| 组件 | 作用 |
| --- | --- |
| `FTPCommand` | 解析和序列化 RFC 959 命令，以及 RFC 2228、2389、2428、3659 的常用扩展（EPSV、EPRT、MLSD、SIZE、MDTM、FEAT、AUTH 等）。 |
| `FTPReply` / `FTPReplyCode` | 表示单行或多行回复，并对回复码分类。 |
| `FTPReplyParser` / `FTPCommandParser` | 增量解析回复和命令，限制行长度和行数。 |
| `FTPHostPort` | 解析和生成 PORT、PASV（227）、EPRT 和 EPSV（229）的地址或端口信息。 |
| `NIOFTPClientHandler` | 等待欢迎消息，依次发送排队的命令，将 1xx 预备回复与最终回复配对，并立即发送 `ABOR`。 |
| `NIOFTPServerCodec` | 服务端编解码器，将字节解码为 `FTPCommand`，将 `FTPReply` 编码为字节。 |
| `FTPDataCollector` | 在流模式下收集数据，直到对端关闭数据连接。 |
| `FTPFacts` | 解析 MLSD 和 MLST 条目。 |
| `NIOFTPError` | 可扩展的错误类型，设计参考 `NIOSSHError`。 |
| `FTPClient` (`NIOFTPAsync`) | 提供高层 async/await 客户端。 |

发送时会拒绝包含 CR 或 LF 的命令和回复，防止命令注入。`PASS` 的 `description` 会隐藏密码。

直接使用 `NIOFTPClientHandler` 获取被动模式数据端口的示例。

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

底层 API 将 4xx 和 5xx 视为有效的协议回复，future 会成功返回。如需对此类回复抛错，请调用 `requirePositive()`。

完整的被动模式传输示例见 [`Sources/NIOFTPClient/main.swift`](Sources/NIOFTPClient/main.swift)。

## 示例程序

```bash
swift run NIOFTPServer /path/to/dir 2121
```

```bash
swift run NIOFTPClient 127.0.0.1 2121 ls
```

```bash
swift run NIOFTPClient 127.0.0.1 2121 put local.txt remote.txt
```

示例客户端基于 `FTPClient`，还支持 `get`、`rm`、`mv` 和 `mkdir`。默认匿名登录，可通过 `FTP_USER` 和 `FTP_PASSWORD` 指定账号和密码。

**示例服务器仅供本地演示和测试。** 它接受任意用户名和密码，只支持被动模式，并在事件循环上执行阻塞式文件 I/O。

## 尚未实现

- FTPS 数据连接的 TLS 会话复用（见上文的 `swift-nio-ssl` 限制）
- 主动模式（PORT/EPRT）数据连接的辅助 API
- `FTPClient` 的连接池和自动重连
