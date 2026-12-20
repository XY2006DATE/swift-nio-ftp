# swift-nio-ftp

[简体中文](README.md) · [English](README.en.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · **Русский** · [हिन्दी](README.hi.md)

[EasyConnection Protocols](https://github.com/XY2006DATE/EasyConnection-Protocols)

Реализация FTP и FTPS на базе [SwiftNIO](https://github.com/apple/swift-nio). Структура пакета основана на [swift-nio-ssh](https://github.com/apple/swift-nio-ssh).

> `swift-nio-ftp` — независимый проект сообщества. Он не связан с Apple или проектом SwiftNIO.

- **`NIOFTP`** · Зависит только от `NIOCore`. Содержит средства разбора и сериализации протокольных сообщений, конечные автоматы и реализации `ChannelHandler`. Соединение устанавливает вызывающий код.
- **`NIOFTPAsync`** · Предоставляет высокоуровневый клиент `FTPClient` с поддержкой async/await на базе `NIOFTP`, `NIOPosix` и `NIOSSL`. Клиент устанавливает соединение, выполняет вход, передаёт данные в пассивном режиме и поддерживает FTPS.

## Установка через Swift Package Manager

Требуются инструменты Swift версии 6.1 или новее. Минимальные версии ОС — iOS 13, macOS 10.15, tvOS 13 и watchOS 6. Добавьте в `Package.swift` следующие зависимости. В примерах используется `ByteBuffer` из `NIOCore`.

```swift
// Зависимости пакета
.package(url: "https://github.com/XY2006DATE/swift-nio-ftp.git", from: "0.1.1"),
.package(url: "https://github.com/apple/swift-nio.git", from: "2.81.0"),

// Зависимости целевого модуля
.product(name: "NIOFTPAsync", package: "swift-nio-ftp"),
.product(name: "NIOCore", package: "swift-nio"),
```

Для примера с низкоуровневым API добавьте в зависимости целевого модуля также `NIOFTP` из `swift-nio-ftp` и `NIOPosix` из `swift-nio`.

## Начало работы с FTPClient

`withConnection` выполняет вход и закрывает соединение, когда замыкание завершает работу, в том числе с ошибкой. По умолчанию используется FTP без шифрования. Для FTPS перед подключением настройте `tls`, как показано в следующем разделе.

```swift
import NIOCore
import NIOFTPAsync

let config = FTPClient.Configuration(host: "ftp.example.com", username: "alice", password: "secret")

try await FTPClient.withConnection(to: config) { client in
    for entry in try await client.list() {  // MLSD
        print(entry.isDirectory ? "d" : "-", entry.size ?? 0, entry.name)
    }

    let readme = try await client.download("readme.txt")  // Загрузка в память. По умолчанию объём ограничен 64 МиБ.
    print(readme.readableBytes)
    try await client.download("big.iso") { chunk in
        // Обработка по блокам. Для регулирования потока следующий блок читается только после завершения обработчика.
        print(chunk.readableBytes)
    }

    try await client.upload(ByteBuffer(string: "hi"), to: "hello.txt")
    try await client.upload(to: "log.txt", append: true) { writer in
        // Потоковая дозапись данных в конец файла.
        try await writer.write(ByteBuffer(string: "line\n"))
    }

    try await client.makeDirectory("backup")
    try await client.rename("hello.txt", to: "backup/hello.txt")
    print(try await client.size(of: "backup/hello.txt"))
}
```

- Если сервер отклоняет команду, высокоуровневый API выдаёт ошибку `NIOFTPError` типа `.negativeReply`. Ответ сервера доступен в `error.reply`.
- Несколько задач могут одновременно обращаться к одному экземпляру `FTPClient`. Операции выполняются по очереди, поскольку одно управляющее соединение допускает только одну передачу за раз. Для параллельной передачи используйте несколько клиентов.
- Клиент сначала пробует `EPSV`, а при неудаче переходит к `PASV`. Чтобы исключить перенаправление на другой узел, по умолчанию клиент игнорирует IP-адрес из ответа `PASV` и использует адрес сервера из управляющего соединения. Задавайте `trustPassiveModeAddress = true`, только если доверяете адресу из ответа.
- Доступны также методы `currentDirectory`, `changeDirectory`, `removeDirectory`, `delete`, `modificationTime`, `features`, `listNames` (`NLST`) и `rawList` (`LIST`). Если сервер поддерживает `REST`, метод `download(_:offset:chunkHandler:)` позволяет возобновить загрузку с указанного смещения в байтах.
- Для команд, не требующих соединения передачи данных, `send(_:)` возвращает окончательный ответ без проверки кода состояния.

## FTPS (FTP поверх TLS, RFC 4217)

```swift
import NIOFTPAsync

var config = FTPClient.Configuration(host: "ftp.example.com", username: "alice", password: "secret")

// В явном режиме клиент по умолчанию подключается к порту 21 и до входа переходит на TLS командой AUTH TLS.
config.tls = FTPClient.TLS(mode: .explicit)

// В неявном режиме TLS запускается сразу. Замените настройку выше следующими двумя строками.
// config.tls = FTPClient.TLS(mode: .implicit)
// config.port = 990
```

- По умолчанию сертификат сервера проверяется по корневым сертификатам, которым доверяет система. Для самоподписанного сертификата или частного центра сертификации настройте `TLSConfiguration.trustRoots`.
- По умолчанию проверяется имя из `host`. Если `host` содержит IP-адрес, клиент не отправляет SNI, а в сертификате должен присутствовать этот IP-адрес. Для проверки другого имени задайте `serverHostname`.
- По умолчанию `PROT P` включает шифрование соединений передачи данных. При `protectDataConnections: false` используется `PROT C`, и шифруется только управляющее соединение, по которому передаются команды и пароли. Содержимое файлов передаётся открытым текстом.
- Если сервер отклоняет `AUTH TLS`, сертификат не заслуживает доверия или имя узла не совпадает, `connect` выдаёт ошибку без перехода на незашифрованный FTP.
- **Повторное использование сеанса** · Используемый клиентом API `swift-nio-ssl` не позволяет повторно использовать сеанс TLS управляющего соединения при передаче данных. Серверы, требующие повторного использования сеанса, отклоняют передачу. Это относится, например, к vsftpd с `require_ssl_reuse=YES` и ProFTPD без `NoSessionReuseRequired`. Для передачи файлов сервер должен разрешать новые сеансы TLS.

Для включения FTPS на демонстрационном сервере укажите `--cert` и `--key`. Для неявного режима добавьте `--implicit`. В демонстрационном клиенте `FTP_TLS=explicit|implicit` задаёт режим, `FTP_CA_FILE` указывает на PEM-файл с сертификатами доверенных центров сертификации, а `FTP_TLS_HOSTNAME` задаёт имя узла для проверки.

```bash
swift run NIOFTPServer /path/to/dir 2121 127.0.0.1 --cert server.pem --key server.key
```

```bash
FTP_TLS=explicit FTP_CA_FILE=ca.pem FTP_TLS_HOSTNAME=localhost swift run NIOFTPClient 127.0.0.1 2121 ls
```

## Низкоуровневый API (NIOFTP)

| Компонент | Назначение |
| --- | --- |
| `FTPCommand` | Разбирает и сериализует команды RFC 959 и распространённые расширения из RFC 2228, 2389, 2428 и 3659, включая EPSV, EPRT, MLSD, SIZE, MDTM, FEAT и AUTH. |
| `FTPReply` / `FTPReplyCode` | Представляют однострочные и многострочные ответы и классифицируют коды ответов. |
| `FTPReplyParser` / `FTPCommandParser` | Разбирают ответы и команды по мере поступления данных, ограничивая длину и количество строк. |
| `FTPHostPort` | Разбирает и форматирует адреса или номера портов для PORT, PASV (227), EPRT и EPSV (229). |
| `NIOFTPClientHandler` | Ожидает приветствия сервера, отправляет команды из очереди по порядку и сопоставляет предварительные ответы 1xx с окончательными. Команду `ABOR` отправляет немедленно. |
| `NIOFTPServerCodec` | На стороне сервера декодирует байты в `FTPCommand` и кодирует `FTPReply` в последовательность байтов. |
| `FTPDataCollector` | В потоковом режиме собирает данные до закрытия соединения передачи данных другой стороной. |
| `FTPFacts` | Разбирает записи MLSD и MLST. |
| `NIOFTPError` | Расширяемый тип ошибки по образцу `NIOSSHError`. |
| `FTPClient` (`NIOFTPAsync`) | Высокоуровневый клиент с поддержкой async/await. |

Для защиты от внедрения команд библиотека отклоняет исходящие команды и ответы, содержащие символы CR или LF. Свойство `description` команды `PASS` скрывает пароль.

В следующем примере `NIOFTPClientHandler` используется напрямую для получения номера порта передачи данных в пассивном режиме.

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

Низкоуровневый API считает ответы 4xx и 5xx допустимыми с точки зрения протокола, поэтому Future завершается успешно. Чтобы такие ответы приводили к ошибке, вызовите `requirePositive()`.

Полный пример передачи в пассивном режиме приведён в [`Sources/NIOFTPClient/main.swift`](Sources/NIOFTPClient/main.swift).

## Примеры программ

```bash
swift run NIOFTPServer /path/to/dir 2121
```

```bash
swift run NIOFTPClient 127.0.0.1 2121 ls
```

```bash
swift run NIOFTPClient 127.0.0.1 2121 put local.txt remote.txt
```

Демонстрационный клиент использует `FTPClient` и также поддерживает команды `get`, `rm`, `mv` и `mkdir`. По умолчанию вход анонимный. Чтобы указать учётные данные, задайте `FTP_USER` и `FTP_PASSWORD`.

**Используйте демонстрационный сервер только для локальных демонстраций и тестов.** Он принимает любые имена пользователей и пароли, поддерживает только пассивный режим и выполняет блокирующие файловые операции в цикле обработки событий.

## Что ещё не реализовано

- Повторное использование сеанса TLS для передачи данных по FTPS (см. ограничение `swift-nio-ssl` выше)
- Вспомогательные средства для установки соединений передачи данных в активном режиме (PORT/EPRT)
- Пул соединений и автоматическое переподключение в `FTPClient`
