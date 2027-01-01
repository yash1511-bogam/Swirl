# Android and Linux stand-ins

Small modules named like the Apple frameworks the engine uses, with just the parts it needs. The engine's code stays the
same on every platform, and none of this is built for Apple's. `Package.swift` adds them when `SWIRL_ANDROID` is set, and on
Linux (by itself there, or with `SWIRL_LINUX`), where `../Linux/CLinux` comes with them: the calls glibc only declares for
`_GNU_SOURCE`, which Swift's Glibc module is built without, and netlink.

| Module | What it's made of |
| --- | --- |
| `Network` | non-blocking sockets and Dispatch. On Android, which network is in use, its interface and routers, comes from Kotlin (`app.network`), and `requiredInterface` binds sockets and name lookups to one network (`AndroidNetwork`). On Linux, `LinuxPaths` watches the system with netlink, `LinuxNetwork` binds to the interface itself (`SO_BINDTODEVICE`), and `LinuxNameLookup` asks the name servers through it (`NameQuery`, tested on a Mac through a link in `Tests/NetworkRouteTests`) |
| `OSLog` | Android's log, only in debug builds; on Linux standard error or what the host chooses (`LogOutput`). Both leave out what Apple's log privacy would: text unless it's public, and hashes for `.private(mask: .hash)` |
| `SQLite3` | swift-toolchain-sqlite |
| `UniformTypeIdentifiers` | a table of media types |
| `AndroidSupport` | translated messages |
| `CTLS` | TLS as a client, which the stand-in's connections lack: a small C shim over the BoringSSL of Swift's Android SDK (`boringssl.h` declares what it uses), or the system's OpenSSL 3 on Linux. NetworkRoute's `TLSStream` drives it in memory for HTTPS proxies and the relay's players, with the certificate always checked |

CryptoKit is replaced by swift-crypto, which has the same types.
