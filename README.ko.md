# swift-nio-ftp

[简体中文](README.md) · [English](README.en.md) · [日本語](README.ja.md) · **한국어** · [Русский](README.ru.md) · [हिन्दी](README.hi.md)

[EasyConnection Protocols](https://github.com/XY2006DATE/EasyConnection-Protocols)

[SwiftNIO](https://github.com/apple/swift-nio)를 기반으로 FTP와 FTPS를 구현한 라이브러리입니다. 패키지 구조는 [swift-nio-ssh](https://github.com/apple/swift-nio-ssh)를 참고했습니다.

> `swift-nio-ftp`는 Apple 및 SwiftNIO 프로젝트와 관련이 없는 독립 커뮤니티 프로젝트입니다.

- **`NIOFTP`** · `NIOCore`에만 의존하며 프로토콜 파싱과 직렬화, 상태 머신, `ChannelHandler` 구현을 제공합니다. 연결은 호출 측에서 직접 설정합니다.
- **`NIOFTPAsync`** · `NIOFTP`, `NIOPosix`, `NIOSSL`을 기반으로 한 고수준 async/await 클라이언트 `FTPClient`를 제공합니다. 연결, 로그인, 수동 모드 데이터 전송, FTPS를 지원합니다.

## Swift Package Manager로 설치하기

Swift 도구 6.1 이상이 필요합니다. 지원하는 최소 OS 버전은 iOS 13, macOS 10.15, tvOS 13, watchOS 6입니다. `Package.swift`에 다음 의존성을 추가하세요. 예제에서는 `NIOCore`의 `ByteBuffer`를 사용합니다.

```swift
// 패키지 의존성
.package(url: "https://github.com/XY2006DATE/swift-nio-ftp.git", from: "0.1.1"),
.package(url: "https://github.com/apple/swift-nio.git", from: "2.81.0"),

// 타깃 의존성
.product(name: "NIOFTPAsync", package: "swift-nio-ftp"),
.product(name: "NIOCore", package: "swift-nio"),
```

아래 저수준 API 예제를 실행하려면 타깃 의존성에 `swift-nio-ftp`의 `NIOFTP`와 `swift-nio`의 `NIOPosix`도 추가하세요.

## FTPClient 시작하기

`withConnection`은 로그인한 뒤 클로저가 정상적으로 반환하거나 오류를 던지면 연결을 닫습니다. 기본값은 평문 FTP입니다. FTPS를 사용하려면 연결하기 전에 다음 절의 예제처럼 `tls`를 설정하세요.

```swift
import NIOCore
import NIOFTPAsync

let config = FTPClient.Configuration(host: "ftp.example.com", username: "alice", password: "secret")

try await FTPClient.withConnection(to: config) { client in
    for entry in try await client.list() {  // MLSD
        print(entry.isDirectory ? "d" : "-", entry.size ?? 0, entry.name)
    }

    let readme = try await client.download("readme.txt")  // 메모리에 읽어 들입니다. 기본 한도는 64 MiB입니다.
    print(readme.readableBytes)
    try await client.download("big.iso") { chunk in
        // 데이터를 청크 단위로 처리합니다. 콜백이 반환될 때까지 다음 읽기를 미뤄 배압을 적용합니다.
        print(chunk.readableBytes)
    }

    try await client.upload(ByteBuffer(string: "hi"), to: "hello.txt")
    try await client.upload(to: "log.txt", append: true) { writer in
        // 데이터를 스트리밍하면서 파일 끝에 덧붙입니다.
        try await writer.write(ByteBuffer(string: "line\n"))
    }

    try await client.makeDirectory("backup")
    try await client.rename("hello.txt", to: "backup/hello.txt")
    print(try await client.size(of: "backup/hello.txt"))
}
```

- 서버가 명령을 거부하면 고수준 API는 `.negativeReply` 유형의 `NIOFTPError`를 던집니다. `error.reply`에서 서버 응답을 확인할 수 있습니다.
- 여러 작업에서 하나의 `FTPClient`를 동시에 호출할 수 있습니다. 제어 연결 하나로는 한 번에 한 건만 전송할 수 있으므로 각 작업은 순서대로 실행됩니다. 병렬로 전송하려면 클라이언트를 여러 개 사용하세요.
- 클라이언트는 먼저 `EPSV`를 시도하고 사용할 수 없으면 `PASV`로 전환합니다. 다른 호스트로 연결이 유도되는 것을 방지하기 위해 기본적으로 `PASV` 응답의 IP 주소를 무시하고 제어 연결의 상대 주소를 사용합니다. 서버가 알려 준 주소를 신뢰할 수 있을 때만 `trustPassiveModeAddress = true`로 설정하세요.
- 이 밖에도 `currentDirectory`, `changeDirectory`, `removeDirectory`, `delete`, `modificationTime`, `features`, `listNames`(`NLST`), `rawList`(`LIST`)를 제공합니다. 서버가 `REST`를 지원하면 `download(_:offset:chunkHandler:)`로 지정한 바이트 위치부터 다운로드를 재개할 수 있습니다.
- 데이터 연결이 필요 없는 명령의 경우 `send(_:)`는 상태 코드를 검사하지 않고 최종 응답을 반환합니다.

## FTPS(FTP over TLS, RFC 4217)

```swift
import NIOFTPAsync

var config = FTPClient.Configuration(host: "ftp.example.com", username: "alice", password: "secret")

// 명시적 모드에서는 기본적으로 포트 21에 연결하고 로그인 전에 AUTH TLS로 TLS를 시작합니다.
config.tls = FTPClient.TLS(mode: .explicit)

// 암시적 모드에서는 연결 즉시 TLS를 시작합니다. 위의 설정을 다음 두 줄로 바꾸세요.
// config.tls = FTPClient.TLS(mode: .implicit)
// config.port = 990
```

- 기본적으로 시스템이 신뢰하는 루트 인증서를 사용해 서버 인증서를 검증합니다. 자체 서명 인증서나 사설 CA를 사용한다면 `TLSConfiguration.trustRoots`를 설정하세요.
- 검증할 이름의 기본값은 `host`입니다. `host`가 IP 주소이면 클라이언트는 SNI를 보내지 않으며 인증서에 해당 IP 주소가 포함되어 있어야 합니다. `serverHostname`으로 검증할 이름을 변경할 수 있습니다.
- 기본적으로 `PROT P`로 데이터 연결도 암호화합니다. `protectDataConnections: false`를 지정하면 `PROT C`를 사용하므로 명령과 비밀번호를 주고받는 제어 연결만 암호화됩니다. 파일 내용은 평문으로 전송됩니다.
- 서버가 `AUTH TLS`를 거부하거나 인증서를 신뢰할 수 없거나 호스트 이름이 일치하지 않으면 `connect`는 오류를 던집니다. 평문 FTP로 전환하지 않습니다.
- **세션 재사용** · 이 클라이언트가 사용하는 `swift-nio-ssl` API는 데이터 연결에서 제어 연결의 TLS 세션을 재사용할 수 없습니다. 세션 재사용이 필수인 서버는 전송을 거부합니다. `require_ssl_reuse=YES`로 설정된 vsftpd와 `NoSessionReuseRequired`를 지정하지 않은 ProFTPD가 대표적입니다. 전송하려면 서버에서 새 TLS 세션을 허용해야 합니다.

예제 서버에서는 `--cert`와 `--key`로 FTPS를 활성화합니다. 암시적 모드를 사용하려면 `--implicit`도 지정하세요. 예제 클라이언트에서는 `FTP_TLS=explicit|implicit`로 모드를 선택하고 `FTP_CA_FILE`로 신뢰할 CA 인증서의 PEM 파일을, `FTP_TLS_HOSTNAME`으로 검증할 호스트 이름을 지정합니다.

```bash
swift run NIOFTPServer /path/to/dir 2121 127.0.0.1 --cert server.pem --key server.key
```

```bash
FTP_TLS=explicit FTP_CA_FILE=ca.pem FTP_TLS_HOSTNAME=localhost swift run NIOFTPClient 127.0.0.1 2121 ls
```

## 저수준 API(NIOFTP)

| 구성 요소 | 기능 |
| --- | --- |
| `FTPCommand` | RFC 959 명령과 RFC 2228, 2389, 2428, 3659의 주요 확장 명령(EPSV, EPRT, MLSD, SIZE, MDTM, FEAT, AUTH 등)을 파싱하고 직렬화합니다. |
| `FTPReply` / `FTPReplyCode` | 한 줄 또는 여러 줄로 된 응답을 표현하고 응답 코드를 분류합니다. |
| `FTPReplyParser` / `FTPCommandParser` | 줄 길이와 줄 수를 제한하며 응답과 명령을 점진적으로 파싱합니다. |
| `FTPHostPort` | PORT, PASV(227), EPRT, EPSV(229)에 쓰이는 주소나 포트 번호를 파싱하고 형식에 맞춰 출력합니다. |
| `NIOFTPClientHandler` | 서버의 첫 응답을 기다린 뒤 대기 중인 명령을 순서대로 보냅니다. 1xx 예비 응답과 최종 응답을 짝짓고 `ABOR`는 즉시 보냅니다. |
| `NIOFTPServerCodec` | 서버에서 바이트를 `FTPCommand`로 디코딩하고 `FTPReply`를 바이트로 인코딩합니다. |
| `FTPDataCollector` | 스트림 모드에서 상대가 데이터 연결을 닫을 때까지 데이터를 수집합니다. |
| `FTPFacts` | MLSD와 MLST 항목을 파싱합니다. |
| `NIOFTPError` | `NIOSSHError`를 참고해 만든 확장 가능한 오류 유형입니다. |
| `FTPClient` (`NIOFTPAsync`) | async/await를 지원하는 고수준 클라이언트입니다. |

명령어 삽입을 방지하기 위해 CR이나 LF가 포함된 명령과 응답의 전송을 거부합니다. `PASS`의 `description`은 비밀번호를 숨깁니다.

다음 예제는 `NIOFTPClientHandler`를 직접 사용해 수동 모드의 데이터 포트를 알아냅니다.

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

저수준 API는 4xx와 5xx도 프로토콜상 유효한 응답으로 처리하므로 Future가 성공합니다. 이 응답을 받았을 때 오류를 던지려면 `requirePositive()`를 호출하세요.

수동 모드 전송의 전체 예제는 [`Sources/NIOFTPClient/main.swift`](Sources/NIOFTPClient/main.swift)를 참고하세요.

## 예제 프로그램

```bash
swift run NIOFTPServer /path/to/dir 2121
```

```bash
swift run NIOFTPClient 127.0.0.1 2121 ls
```

```bash
swift run NIOFTPClient 127.0.0.1 2121 put local.txt remote.txt
```

예제 클라이언트는 `FTPClient`를 사용하며 `get`, `rm`, `mv`, `mkdir`도 지원합니다. 기본적으로 익명으로 로그인합니다. 계정으로 로그인하려면 `FTP_USER`와 `FTP_PASSWORD`를 설정하세요.

**예제 서버는 로컬 데모와 테스트에만 사용하세요.** 모든 사용자 이름과 비밀번호를 허용하며 수동 모드만 지원합니다. 파일 입출력 중에는 이벤트 루프가 차단됩니다.

## 아직 구현되지 않은 기능

- FTPS 데이터 연결에서 TLS 세션 재사용(위의 `swift-nio-ssl` 제약 사항 참고)
- 능동 모드 데이터 연결을 위한 보조 API(PORT/EPRT)
- `FTPClient`의 연결 풀과 자동 재연결
