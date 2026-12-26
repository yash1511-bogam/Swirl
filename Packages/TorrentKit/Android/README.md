# Android stand-ins

Small modules named like the Apple frameworks the engine uses, with just the parts it needs. The engine's code stays the
same on every platform, and none of this is built for Apple's. `Package.swift` adds them when `SWIRL_ANDROID` is set.

| Module | What it's made of |
| --- | --- |
| `Network` | non-blocking sockets and Dispatch |
| `OSLog` | Android's log |
| `SQLite3` | swift-toolchain-sqlite |
| `UniformTypeIdentifiers` | a table of media types |
| `AndroidSupport` | translated messages |

CryptoKit is replaced by swift-crypto, which has the same types.
