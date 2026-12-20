# swift-nio-ftp

[简体中文](README.md) · [English](README.en.md) · **日本語** · [한국어](README.ko.md) · [Русский](README.ru.md) · [हिन्दी](README.hi.md)

[EasyConnection Protocols](https://github.com/XY2006DATE/EasyConnection-Protocols)

[SwiftNIO](https://github.com/apple/swift-nio) を使った FTP / FTPS の実装です。[swift-nio-ssh](https://github.com/apple/swift-nio-ssh) を参考に設計しています。

> `swift-nio-ftp` はコミュニティが独自に開発しており、Apple および SwiftNIO プロジェクトとは関係ありません。

- **`NIOFTP`** · `NIOCore` だけに依存します。プロトコルの解析とシリアライズ、状態機械、`ChannelHandler` の実装を提供します。接続は呼び出し側で確立します。
- **`NIOFTPAsync`** · `NIOFTP`、`NIOPosix`、`NIOSSL` を使った高水準の async/await クライアント `FTPClient` を提供します。接続、ログイン、パッシブモードでのデータ転送、FTPS に対応します。

## Swift Package Manager での導入

Swift ツール 6.1 以降が必要です。対応 OS は iOS 13、macOS 10.15、tvOS 13、watchOS 6 以降です。次の依存関係を `Package.swift` に追加します。サンプルでは `NIOCore` の `ByteBuffer` を使います。

```swift
// パッケージの依存関係
.package(url: "https://github.com/XY2006DATE/swift-nio-ftp.git", from: "0.1.1"),
.package(url: "https://github.com/apple/swift-nio.git", from: "2.81.0"),

// ターゲットの依存関係
.product(name: "NIOFTPAsync", package: "swift-nio-ftp"),
.product(name: "NIOCore", package: "swift-nio"),
```

後述の低水準 API の例を試す場合は、`swift-nio-ftp` の `NIOFTP` と `swift-nio` の `NIOPosix` もターゲットの依存関係に追加してください。

## FTPClient の基本的な使い方

`withConnection` はログインを行い、クロージャが正常に終了した場合もエラーをスローした場合も接続を閉じます。デフォルトは平文の FTP です。FTPS を使うには、接続する前に次のセクションのように `tls` を設定します。

```swift
import NIOCore
import NIOFTPAsync

let config = FTPClient.Configuration(host: "ftp.example.com", username: "alice", password: "secret")

try await FTPClient.withConnection(to: config) { client in
    for entry in try await client.list() {  // MLSD
        print(entry.isDirectory ? "d" : "-", entry.size ?? 0, entry.name)
    }

    let readme = try await client.download("readme.txt")  // メモリに読み込む。デフォルトの上限は 64 MiB。
    print(readme.readableBytes)
    try await client.download("big.iso") { chunk in
        // チャンクごとに処理する。コールバックが戻るまで次の読み取りを待つことでバックプレッシャーがかかる。
        print(chunk.readableBytes)
    }

    try await client.upload(ByteBuffer(string: "hi"), to: "hello.txt")
    try await client.upload(to: "log.txt", append: true) { writer in
        // データをストリームでファイルの末尾に追記する。
        try await writer.write(ByteBuffer(string: "line\n"))
    }

    try await client.makeDirectory("backup")
    try await client.rename("hello.txt", to: "backup/hello.txt")
    print(try await client.size(of: "backup/hello.txt"))
}
```

- サーバーがコマンドを拒否すると、高水準 API は型が `.negativeReply` の `NIOFTPError` をスローします。サーバーの応答は `error.reply` で確認できます。
- 複数のタスクから同じ `FTPClient` を同時に呼び出せます。1 本の制御接続で同時に実行できる転送は 1 件のため、操作は順番に実行されます。並列転送には複数のクライアントを使います。
- クライアントはまず `EPSV` を試し、使えない場合は `PASV` に切り替えます。別のホストへの誘導を防ぐため、デフォルトでは `PASV` 応答の IP アドレスを無視し、制御接続の相手先アドレスを使います。通知されたアドレスを信頼できる場合に限り `trustPassiveModeAddress = true` を設定してください。
- ほかに `currentDirectory`、`changeDirectory`、`removeDirectory`、`delete`、`modificationTime`、`features`、`listNames`（`NLST`）、`rawList`（`LIST`）があります。サーバーが `REST` に対応していれば、`download(_:offset:chunkHandler:)` で指定したバイト位置からダウンロードを再開できます。
- データ接続が不要なコマンドでは、`send(_:)` がステータスコードを判定せずに最終応答を返します。

## FTPS（FTP over TLS、RFC 4217）

```swift
import NIOFTPAsync

var config = FTPClient.Configuration(host: "ftp.example.com", username: "alice", password: "secret")

// 明示的 FTPS はデフォルトでポート 21 に接続し、ログイン前に AUTH TLS で TLS に切り替える。
config.tls = FTPClient.TLS(mode: .explicit)

// 暗黙的 FTPS は接続直後に TLS を開始する。上の設定を次の 2 行に置き換える。
// config.tls = FTPClient.TLS(mode: .implicit)
// config.port = 990
```

- デフォルトではシステムが信頼するルート証明書を使ってサーバー証明書を検証します。自己署名証明書やプライベート CA を使う場合は `TLSConfiguration.trustRoots` を設定します。
- 検証に使う名前はデフォルトで `host` です。`host` が IP アドレスの場合、クライアントは SNI を送信せず、証明書にその IP アドレスが含まれている必要があります。検証する名前は `serverHostname` で変更できます。
- デフォルトでは `PROT P` でデータ接続も暗号化します。`protectDataConnections: false` を指定すると `PROT C` が使われ、コマンドやパスワードをやり取りする制御接続だけが暗号化されます。ファイルの内容は平文で転送されます。
- サーバーが `AUTH TLS` を拒否した場合、証明書を信頼できない場合、またはホスト名が一致しない場合、`connect` はエラーをスローします。平文の FTP には切り替わりません。
- **セッションの再利用** · このクライアントが使う `swift-nio-ssl` の API では、制御接続の TLS セッションをデータ接続で再利用できません。再利用を必須とするサーバーは転送を拒否します。たとえば `require_ssl_reuse=YES` の vsftpd や `NoSessionReuseRequired` が未指定の ProFTPD が該当します。転送には、新しい TLS セッションを許可するサーバー設定が必要です。

サンプルサーバーでは `--cert` と `--key` で FTPS を有効にします。暗黙的 FTPS の場合は `--implicit` も指定します。サンプルクライアントでは `FTP_TLS=explicit|implicit` でモード、`FTP_CA_FILE` で信頼する CA 証明書の PEM ファイル、`FTP_TLS_HOSTNAME` で検証するホスト名を指定します。

```bash
swift run NIOFTPServer /path/to/dir 2121 127.0.0.1 --cert server.pem --key server.key
```

```bash
FTP_TLS=explicit FTP_CA_FILE=ca.pem FTP_TLS_HOSTNAME=localhost swift run NIOFTPClient 127.0.0.1 2121 ls
```

## 低水準 API（NIOFTP）

| コンポーネント | 役割 |
| --- | --- |
| `FTPCommand` | RFC 959 のコマンドと RFC 2228、2389、2428、3659 の主な拡張コマンド（EPSV、EPRT、MLSD、SIZE、MDTM、FEAT、AUTH など）を解析、シリアライズします。 |
| `FTPReply` / `FTPReplyCode` | 単一行と複数行の応答を表現し、応答コードを分類します。 |
| `FTPReplyParser` / `FTPCommandParser` | 行の長さと行数に上限を設けて、応答とコマンドを逐次解析します。 |
| `FTPHostPort` | PORT、PASV（227）、EPRT、EPSV（229）用のアドレスやポート番号を解析、整形します。 |
| `NIOFTPClientHandler` | サーバーの初期応答を待ち、キュー内のコマンドを順に送信し、1xx の予備応答と最終応答を対応付けます。`ABOR` は即座に送信します。 |
| `NIOFTPServerCodec` | サーバー側でバイト列を `FTPCommand` にデコードし、`FTPReply` をバイト列にエンコードします。 |
| `FTPDataCollector` | ストリームモードで相手がデータ接続を閉じるまでデータを収集します。 |
| `FTPFacts` | MLSD と MLST のエントリを解析します。 |
| `NIOFTPError` | `NIOSSHError` を参考にした拡張可能なエラー型です。 |
| `FTPClient` (`NIOFTPAsync`) | async/await 対応の高水準クライアントです。 |

コマンドインジェクションを防ぐため、CR または LF を含むコマンドや応答の送信は拒否されます。`PASS` の `description` にはパスワードが表示されません。

次の例では `NIOFTPClientHandler` を直接使ってパッシブモードのデータポートを取得します。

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

低水準 API は 4xx と 5xx もプロトコル上の有効な応答として扱うため、Future は成功します。これらの応答でエラーをスローするには `requirePositive()` を呼び出してください。

パッシブモードでの転送の全体例は [`Sources/NIOFTPClient/main.swift`](Sources/NIOFTPClient/main.swift) を参照してください。

## サンプルプログラム

```bash
swift run NIOFTPServer /path/to/dir 2121
```

```bash
swift run NIOFTPClient 127.0.0.1 2121 ls
```

```bash
swift run NIOFTPClient 127.0.0.1 2121 put local.txt remote.txt
```

サンプルクライアントは `FTPClient` を使い、`get`、`rm`、`mv`、`mkdir` にも対応します。デフォルトは匿名ログインです。認証情報を指定するには `FTP_USER` と `FTP_PASSWORD` を設定します。

**サンプルサーバーはローカルでのデモとテスト専用です。** 任意のユーザー名とパスワードを受け入れ、パッシブモードのみに対応します。ファイルの入出力はイベントループ上で同期的に行うため、その間はイベントループがブロックされます。

## 未実装の機能

- FTPS のデータ接続での TLS セッション再利用（前述の `swift-nio-ssl` の制約を参照）
- アクティブモードのデータ接続を補助する API（PORT/EPRT）
- `FTPClient` の接続プールと自動再接続
