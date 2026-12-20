# swift-nio-ftp

[简体中文](README.md) · [English](README.en.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Русский](README.ru.md) · **हिन्दी**

[EasyConnection Protocols](https://github.com/XY2006DATE/EasyConnection-Protocols)

[SwiftNIO](https://github.com/apple/swift-nio) पर आधारित यह लाइब्रेरी FTP और FTPS लागू करती है। इसकी संरचना [swift-nio-ssh](https://github.com/apple/swift-nio-ssh) से प्रेरित है।

> `swift-nio-ftp` समुदाय का स्वतंत्र प्रोजेक्ट है। इसका Apple या SwiftNIO प्रोजेक्ट से कोई संबंध नहीं है।

- **`NIOFTP`** · यह सिर्फ़ `NIOCore` पर निर्भर है। इसमें प्रोटोकॉल संदेशों की पार्सिंग और सीरियलाइज़ेशन, स्टेट मशीन और `ChannelHandler` के इम्प्लीमेंटेशन शामिल हैं। कनेक्शन खोलने की ज़िम्मेदारी कॉल करने वाले कोड की है।
- **`NIOFTPAsync`** · यह `NIOFTP`, `NIOPosix` और `NIOSSL` पर बना उच्च-स्तरीय async/await क्लाइंट `FTPClient` उपलब्ध कराता है। यह कनेक्शन, लॉगिन, पैसिव मोड में डेटा ट्रांसफ़र और FTPS संभालता है।

## Swift Package Manager से इंस्टॉल करें

Swift टूल्स का संस्करण 6.1 या उसके बाद का होना चाहिए। न्यूनतम समर्थित OS संस्करण iOS 13, macOS 10.15, tvOS 13 और watchOS 6 हैं। `Package.swift` में नीचे दी गई डिपेंडेंसी जोड़ें। उदाहरणों में `NIOCore` के `ByteBuffer` का इस्तेमाल किया गया है।

```swift
// पैकेज की डिपेंडेंसी
.package(url: "https://github.com/XY2006DATE/swift-nio-ftp.git", from: "0.1.1"),
.package(url: "https://github.com/apple/swift-nio.git", from: "2.81.0"),

// टारगेट की डिपेंडेंसी
.product(name: "NIOFTPAsync", package: "swift-nio-ftp"),
.product(name: "NIOCore", package: "swift-nio"),
```

नीचे दिए गए निम्न-स्तरीय API के उदाहरण के लिए टारगेट की डिपेंडेंसी में `swift-nio-ftp` से `NIOFTP` और `swift-nio` से `NIOPosix` भी जोड़ें।

## FTPClient से शुरुआत

`withConnection` लॉगिन करता है और क्लोज़र के पूरा होने या त्रुटि देने पर कनेक्शन बंद कर देता है। डिफ़ॉल्ट रूप से FTP बिना एन्क्रिप्शन के चलता है। FTPS के लिए कनेक्ट करने से पहले अगले अनुभाग में दिखाए अनुसार `tls` सेट करें।

```swift
import NIOCore
import NIOFTPAsync

let config = FTPClient.Configuration(host: "ftp.example.com", username: "alice", password: "secret")

try await FTPClient.withConnection(to: config) { client in
    for entry in try await client.list() {  // MLSD
        print(entry.isDirectory ? "d" : "-", entry.size ?? 0, entry.name)
    }

    let readme = try await client.download("readme.txt")  // डेटा मेमोरी में रखें। डिफ़ॉल्ट सीमा 64 MiB है।
    print(readme.readableBytes)
    try await client.download("big.iso") { chunk in
        // एक बार में एक हिस्सा प्रोसेस करें। बैकप्रेशर के लिए अगला हिस्सा पढ़ने से पहले कॉलबैक के पूरा होने का इंतज़ार किया जाता है।
        print(chunk.readableBytes)
    }

    try await client.upload(ByteBuffer(string: "hi"), to: "hello.txt")
    try await client.upload(to: "log.txt", append: true) { writer in
        // स्ट्रीम से आने वाला डेटा फ़ाइल के अंत में जोड़ें।
        try await writer.write(ByteBuffer(string: "line\n"))
    }

    try await client.makeDirectory("backup")
    try await client.rename("hello.txt", to: "backup/hello.txt")
    print(try await client.size(of: "backup/hello.txt"))
}
```

- सर्वर के कमांड अस्वीकार करने पर उच्च-स्तरीय API `.negativeReply` प्रकार की `NIOFTPError` त्रुटि देता है। सर्वर का जवाब `error.reply` में देखें।
- कई टास्क एक ही `FTPClient` को एक साथ कॉल कर सकते हैं। एक कंट्रोल कनेक्शन पर एक बार में सिर्फ़ एक ट्रांसफ़र हो सकता है, इसलिए ऑपरेशन बारी-बारी से होते हैं। एक साथ कई ट्रांसफ़र करने के लिए अलग-अलग क्लाइंट इस्तेमाल करें।
- क्लाइंट पहले `EPSV` आज़माता है और विफल होने पर `PASV` इस्तेमाल करता है। किसी दूसरे होस्ट पर रीडायरेक्ट होने से बचने के लिए क्लाइंट डिफ़ॉल्ट रूप से `PASV` के जवाब में मिला IP पता अनदेखा करता है और कंट्रोल कनेक्शन वाले सर्वर का पता इस्तेमाल करता है। जवाब में मिले पते पर भरोसा हो तभी `trustPassiveModeAddress = true` सेट करें।
- अन्य उपलब्ध मेथड हैं `currentDirectory`, `changeDirectory`, `removeDirectory`, `delete`, `modificationTime`, `features`, `listNames` (`NLST`) और `rawList` (`LIST`)। यदि सर्वर `REST` का समर्थन करता है, तो `download(_:offset:chunkHandler:)` से दिए गए बाइट ऑफ़सेट से डाउनलोड फिर शुरू कर सकते हैं।
- जिन कमांड के लिए डेटा कनेक्शन की ज़रूरत नहीं है, उनके लिए `send(_:)` स्टेटस कोड जाँचे बिना अंतिम जवाब लौटाता है।

## FTPS (TLS पर FTP, RFC 4217)

```swift
import NIOFTPAsync

var config = FTPClient.Configuration(host: "ftp.example.com", username: "alice", password: "secret")

// एक्सप्लिसिट मोड में क्लाइंट डिफ़ॉल्ट रूप से पोर्ट 21 पर कनेक्ट होता है और लॉगिन से पहले AUTH TLS से TLS शुरू करता है।
config.tls = FTPClient.TLS(mode: .explicit)

// इम्प्लिसिट मोड में कनेक्ट होते ही TLS शुरू हो जाता है। ऊपर की सेटिंग को इन दो पंक्तियों से बदलें।
// config.tls = FTPClient.TLS(mode: .implicit)
// config.port = 990
```

- डिफ़ॉल्ट रूप से सर्वर का सर्टिफ़िकेट सिस्टम के भरोसेमंद रूट सर्टिफ़िकेट के आधार पर जाँचा जाता है। खुद से साइन किए गए सर्टिफ़िकेट या निजी CA के लिए `TLSConfiguration.trustRoots` सेट करें।
- डिफ़ॉल्ट रूप से जाँच के लिए `host` में दिया गया नाम इस्तेमाल होता है। अगर `host` एक IP पता है, तो क्लाइंट SNI नहीं भेजता और सर्टिफ़िकेट में वही IP पता होना ज़रूरी है। किसी दूसरे नाम की जाँच के लिए `serverHostname` सेट करें।
- डिफ़ॉल्ट रूप से `PROT P` डेटा कनेक्शन को भी एन्क्रिप्ट करता है। `protectDataConnections: false` सेट करने पर `PROT C` इस्तेमाल होता है और सिर्फ़ कमांड और पासवर्ड वाला कंट्रोल कनेक्शन एन्क्रिप्ट होता है। फ़ाइल की सामग्री बिना एन्क्रिप्शन के भेजी जाती है।
- अगर सर्वर `AUTH TLS` अस्वीकार कर दे, सर्टिफ़िकेट भरोसेमंद न हो या होस्ट का नाम मेल न खाए, तो `connect` त्रुटि देता है। क्लाइंट बिना एन्क्रिप्शन वाले FTP पर वापस नहीं जाता।
- **सेशन का दोबारा इस्तेमाल** · इस क्लाइंट में इस्तेमाल होने वाला `swift-nio-ssl` API डेटा कनेक्शन पर कंट्रोल कनेक्शन का TLS सेशन दोबारा इस्तेमाल नहीं कर सकता। जिन सर्वर पर ऐसा करना अनिवार्य है, वे ट्रांसफ़र अस्वीकार कर देते हैं। इनमें `require_ssl_reuse=YES` वाला vsftpd और `NoSessionReuseRequired` के बिना कॉन्फ़िगर किया गया ProFTPD शामिल हैं। ट्रांसफ़र के लिए सर्वर पर नए TLS सेशन की अनुमति होनी चाहिए।

उदाहरण के सर्वर पर `--cert` और `--key` से FTPS चालू करें। इम्प्लिसिट मोड के लिए `--implicit` भी जोड़ें। उदाहरण के क्लाइंट में `FTP_TLS=explicit|implicit` से मोड चुनें, `FTP_CA_FILE` में भरोसेमंद CA सर्टिफ़िकेट की PEM फ़ाइल का पथ दें और `FTP_TLS_HOSTNAME` में जाँच के लिए होस्ट का नाम दें।

```bash
swift run NIOFTPServer /path/to/dir 2121 127.0.0.1 --cert server.pem --key server.key
```

```bash
FTP_TLS=explicit FTP_CA_FILE=ca.pem FTP_TLS_HOSTNAME=localhost swift run NIOFTPClient 127.0.0.1 2121 ls
```

## निम्न-स्तरीय API (NIOFTP)

| घटक | काम |
| --- | --- |
| `FTPCommand` | RFC 959 के कमांड और RFC 2228, 2389, 2428 व 3659 के आम एक्सटेंशन की पार्सिंग और सीरियलाइज़ेशन करता है। इनमें EPSV, EPRT, MLSD, SIZE, MDTM, FEAT और AUTH शामिल हैं। |
| `FTPReply` / `FTPReplyCode` | एक या कई पंक्तियों वाले जवाब दर्शाते हैं और जवाब के कोड को श्रेणियों में बाँटते हैं। |
| `FTPReplyParser` / `FTPCommandParser` | डेटा आते ही जवाब और कमांड को क्रमशः पार्स करते हैं। पंक्तियों की लंबाई और संख्या की सीमा तय रहती है। |
| `FTPHostPort` | PORT, PASV (227), EPRT और EPSV (229) के पते या पोर्ट नंबर पार्स और फ़ॉर्मैट करता है। |
| `NIOFTPClientHandler` | सर्वर के शुरुआती संदेश का इंतज़ार करता है, कतार में लगे कमांड क्रम से भेजता है और शुरुआती 1xx जवाबों को उनके अंतिम जवाबों से मिलाता है। `ABOR` तुरंत भेजता है। |
| `NIOFTPServerCodec` | सर्वर पर बाइट को `FTPCommand` में डिकोड करता है और `FTPReply` को बाइट में एनकोड करता है। |
| `FTPDataCollector` | स्ट्रीम मोड में दूसरे पक्ष के डेटा कनेक्शन बंद करने तक डेटा इकट्ठा करता है। |
| `FTPFacts` | MLSD और MLST की प्रविष्टियाँ पार्स करता है। |
| `NIOFTPError` | `NIOSSHError` की तर्ज़ पर बनाया गया त्रुटि प्रकार है, जिसे आगे बढ़ाया जा सकता है। |
| `FTPClient` (`NIOFTPAsync`) | async/await वाला उच्च-स्तरीय क्लाइंट है। |

कमांड इंजेक्शन रोकने के लिए लाइब्रेरी ऐसे कमांड और जवाब भेजने से इनकार करती है जिनमें CR या LF हो। `PASS` का `description` पासवर्ड छिपाता है।

अगले उदाहरण में पैसिव मोड का डेटा पोर्ट जानने के लिए सीधे `NIOFTPClientHandler` का इस्तेमाल किया गया है।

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

निम्न-स्तरीय API प्रोटोकॉल के अनुसार 4xx और 5xx को भी मान्य जवाब मानता है, इसलिए Future सफलतापूर्वक पूरा होता है। ऐसे जवाब पर त्रुटि पाने के लिए `requirePositive()` कॉल करें।

पैसिव मोड में ट्रांसफ़र का पूरा उदाहरण [`Sources/NIOFTPClient/main.swift`](Sources/NIOFTPClient/main.swift) में देखें।

## उदाहरण प्रोग्राम

```bash
swift run NIOFTPServer /path/to/dir 2121
```

```bash
swift run NIOFTPClient 127.0.0.1 2121 ls
```

```bash
swift run NIOFTPClient 127.0.0.1 2121 put local.txt remote.txt
```

उदाहरण का क्लाइंट `FTPClient` का इस्तेमाल करता है और `get`, `rm`, `mv` व `mkdir` भी चलाता है। डिफ़ॉल्ट रूप से लॉगिन गुमनाम होता है। अपने खाते से लॉगिन करने के लिए `FTP_USER` और `FTP_PASSWORD` सेट करें।

**उदाहरण का सर्वर सिर्फ़ स्थानीय डेमो और टेस्ट के लिए इस्तेमाल करें।** यह कोई भी उपयोगकर्ता नाम और पासवर्ड स्वीकार करता है और सिर्फ़ पैसिव मोड में चलता है। फ़ाइल पढ़ने या लिखने के दौरान इवेंट लूप ब्लॉक रहता है।

## अभी उपलब्ध नहीं हैं

- FTPS डेटा कनेक्शन पर TLS सेशन का दोबारा इस्तेमाल (ऊपर `swift-nio-ssl` की सीमा देखें)
- ऐक्टिव मोड में डेटा कनेक्शन के लिए सहायक API (PORT/EPRT)
- `FTPClient` में कनेक्शन पूल और अपने आप दोबारा कनेक्ट होने की सुविधा
