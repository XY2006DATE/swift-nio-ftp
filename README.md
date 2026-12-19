# swift-nio-ftp

基于 [SwiftNIO](https://github.com/apple/swift-nio) 的 FTP 协议实现，结构参照 [swift-nio-ssh](https://github.com/apple/swift-nio-ssh)。

> Apple 没有官方的 `swift-nio-ftp`。这是一个独立实现，和 Apple 及 SwiftNIO 项目没有关系。

两个库：

- **`NIOFTP`**：和 NIOSSH 一样只依赖 `NIOCore`，只实现协议本身（解析、序列化、状态机、`ChannelHandler`），不负责建立连接。
- **`NIOFTPAsync`**：基于 `NIOFTP` + `NIOPosix` + `NIOSSL` 的 async/await 高层客户端 `FTPClient`，负责连接、登录、被动模式数据连接和 FTPS。

## 快速上手（FTPClient）

```swift
import NIOFTPAsync

let config = FTPClient.Configuration(host: "ftp.example.com", username: "alice", password: "secret")

try await FTPClient.withConnection(to: config) { client in
    for entry in try await client.list() {           // MLSD
        print(entry.isDirectory ? "d" : "-", entry.size ?? 0, entry.name)
    }

    let readme = try await client.download("readme.txt")          // 读入内存（有大小上限）
    try await client.download("big.iso") { chunk in /* 流式处理，带背压 */ }

    try await client.upload(ByteBuffer(string: "hi"), to: "hello.txt")
    try await client.upload(to: "log.txt", append: true) { writer in  // 流式上传
        try await writer.write(ByteBuffer(string: "line\n"))
    }

    try await client.makeDirectory("backup")
    try await client.rename("hello.txt", to: "backup/hello.txt")
    print(try await client.size(of: "backup/hello.txt"))
}
```

- 命令失败时抛 `NIOFTPError`，类型为 `.negativeReply`，服务器的回复在 `error.reply` 里。
- 同一个 `FTPClient` 可以被多个 Task 并发调用，操作会排队依次执行（FTP 一条控制连接同时只能有一个传输）；需要并行传输就开多个客户端。
- 优先用 EPSV，不支持时退回 PASV。默认忽略 PASV 回复里的 IP，数据连接一律连到控制连接的对端地址（防止服务器把客户端引到别的主机）；需要时设 `trustPassiveModeAddress = true`。
- FTPS：设置 `tls` 即可，见下一节。
- 其他方法：`currentDirectory`、`changeDirectory`、`removeDirectory`、`delete`、`modificationTime`、`features`、`listNames`(NLST)、`rawList`(LIST)、`download(_:offset:)`(REST 断点续传)，以及发送任意命令的 `send(_:)`。

## FTPS（FTP over TLS，RFC 4217）

```swift
var config = FTPClient.Configuration(host: "ftp.example.com", username: "alice", password: "secret")
config.tls = FTPClient.TLS(mode: .explicit)   // 先明文连接，再 AUTH TLS 升级；默认端口 21
// config.tls = FTPClient.TLS(mode: .implicit); config.port = 990   // 一连上就是 TLS
```

- 默认用系统根证书校验服务器证书；自签名证书可以通过 `TLSConfiguration.trustRoots` 指定 CA。
- 校验用的名字默认取 `host`；`host` 是 IP 时不发 SNI，证书里必须包含该 IP。可用 `serverHostname` 覆盖。
- 默认 `PROT P`，数据连接也加密；`protectDataConnections: false` 则只加密控制连接（`PROT C`），只保护密码。
- AUTH TLS 被拒、证书不受信任或主机名不匹配时，`connect` 会直接抛错，不会退回明文。
- **限制**：swift-nio-ssl 没有客户端 TLS 会话复用的 API，因此要求数据连接复用控制连接 TLS 会话的服务器会拒绝数据传输（如 vsftpd 默认的 `require_ssl_reuse=YES`、ProFTPD 未设 `NoSessionReuseRequired` 时）。需要在服务器端关闭该要求。

示例服务端用 `--cert`/`--key` 开启 FTPS，加 `--implicit` 则为隐式 FTPS；示例客户端用环境变量 `FTP_TLS=explicit|implicit`、`FTP_CA_FILE`、`FTP_TLS_HOSTNAME`。

```bash
swift run NIOFTPServer /path/to/dir 2121 127.0.0.1 --cert server.pem --key server.key
```

```bash
FTP_TLS=explicit FTP_CA_FILE=ca.pem FTP_TLS_HOSTNAME=localhost swift run NIOFTPClient 127.0.0.1 2121 ls
```

## 底层 API（NIOFTP）

| 组件 | 作用 |
|---|---|
| `FTPCommand` | RFC 959 命令，以及 RFC 2228/2389/2428/3659 的常用扩展（EPSV、EPRT、MLSD、SIZE、MDTM、FEAT、AUTH…），可解析、可序列化 |
| `FTPReply` / `FTPReplyCode` | 回复（支持多行回复）和回复码分类 |
| `FTPReplyParser` / `FTPCommandParser` | 增量解析器，带行长度/行数上限 |
| `FTPHostPort` | 解析/生成 PORT、PASV(227)、EPRT、EPSV(229) |
| `NIOFTPClientHandler` | 客户端控制连接：等待欢迎语、命令排队逐条发送、匹配 1xx 预备回复与最终回复、`ABOR` 立即发送 |
| `NIOFTPServerCodec` | 服务端编解码：字节 → `FTPCommand`，`FTPReply` → 字节 |
| `FTPDataCollector` | 数据连接：收集字节直到对端关闭（stream 模式） |
| `FTPFacts` | 解析 MLSD/MLST 条目 |
| `NIOFTPError` | 与 `NIOSSHError` 同样的可扩展错误类型 |
| `FTPClient`（NIOFTPAsync） | async/await 高层客户端 |

写出的命令和回复如果含有 CR/LF 会被拒绝，防止命令注入；`PASS` 的 `description` 会隐藏密码。

直接使用 handler：

```swift
let greeting = loop.makePromise(of: FTPReply.self)
let channel = try await ClientBootstrap(group: loop)
    .channelInitializer { channel in
        channel.eventLoop.makeCompletedFuture {
            try channel.pipeline.syncOperations.addHandler(NIOFTPClientHandler(greetingPromise: greeting))
        }
    }
    .connect(host: "ftp.example.com", port: 21).get()

_ = try await greeting.futureResult.get()
try await channel.sendFTPCommand(.user("anonymous")).get()
try await channel.sendFTPCommand(.pass("guest")).get().requirePositive()
let epsv = try await channel.sendFTPCommand(.epsv).get()
let dataPort = try FTPHostPort(extendedPassiveReply: epsv).port
```

4xx/5xx 回复是正常的协议应答，会让 future 成功返回；需要当作错误时调用 `requirePositive()`。
完整的被动模式数据传输见 `Sources/NIOFTPClient/main.swift`。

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

客户端示例还支持 `get`、`rm`、`mv`、`mkdir`，它就是用 `FTPClient` 写的，可以当作用法参考。

示例服务端接受任何用户名和密码、只支持被动模式、在 event loop 上做阻塞文件 I/O，仅用于演示和测试。

## 尚未实现

- FTPS 的 TLS 会话复用（受限于 swift-nio-ssl，见上文）
- 主动模式（PORT/EPRT）数据连接的辅助代码
- `FTPClient` 的连接池 / 自动重连
