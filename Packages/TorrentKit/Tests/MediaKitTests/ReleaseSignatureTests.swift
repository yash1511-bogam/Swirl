#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation
import Testing

@testable import MediaKit

/// Uses the real files of two yt-dlp releases, which are at the end.
@Suite("The signature of a yt-dlp release")
struct ReleaseSignatureTests {
  /// Where the parts of the signature are: its unsigned details, which nothing depends on, and the sizes before each part.
  private static let unsigned = 40..<50, sizes = [1, 7, 38, 52]

  private func isValid(_ signature: Data, _ sums: Data = Self.sums) -> Bool { ReleaseSignature.isValid(signature, for: sums) }

  @Test func acceptsARealRelease() {
    #expect(Self.sums.count == 1595)
    #expect(Self.signature.count == 566)
    #expect(isValid(Self.signature))
    // Data that's part of something larger doesn't start at 0.
    #expect(isValid((Data([1, 2, 3]) + Self.signature).dropFirst(3), (Data([1, 2, 3]) + Self.sums).dropFirst(3)))
  }

  #if canImport(CryptoKit)
  /// Puts the key back into the packet it came from, whose SHA-1 is the fingerprint that yt-dlp's key is known by.
  @Test func hasTheKeyWithTheKnownFingerprint() {
    let made = Data([0x63, 0xFB, 0xF0, 0x2E]), modulus = ReleaseSignature.key.dropFirst(9).prefix(512), exponent = ReleaseSignature.key.suffix(3)
    let packet = Data([4]) + made + Data([1, 0x10, 0]) + modulus + Data([0, 17]) + exponent
    let fingerprint = Insecure.SHA1.hash(data: Data([0x99, 2, 13]) + packet).map { String(format: "%02X", $0) }.joined()
    #expect(packet.count == 525)
    #expect(fingerprint == "AC0CBBE6848D6A873464AF4E57CF65933B5A7581")
  }
  #endif

  @Test func refusesAChangedList() {
    for index in stride(from: 0, to: Self.sums.count, by: 7) {
      var sums = Self.sums
      sums[index] ^= 1
      #expect(!isValid(Self.signature, sums), "\(index)")
    }
    #expect(!isValid(Self.signature, Self.sums + Data("\n".utf8)))
    #expect(!isValid(Self.signature, Self.sums.dropLast()))
    #expect(!isValid(Self.signature, Data()))
  }

  @Test func refusesAnOldReleaseUnderANewName() {
    #expect(ReleaseSignature.isRecent(Self.signature, for: "2026.12.12") && ReleaseSignature.isRecent(Self.signature, for: "2026.12.12.1"))
    #expect(!ReleaseSignature.isRecent(Self.signature, for: "2026.12.20") && !ReleaseSignature.isRecent(Self.signature, for: "2027.01.01"))
    #expect(!ReleaseSignature.isRecent(Data(), for: "2026.12.12") && !ReleaseSignature.isRecent(Self.signature, for: "new"))
    #expect(!ReleaseSignature.isRecent(Self.otherSignature, for: "2026.12.12"))
  }

  @Test func refusesTheSignatureOfAnotherRelease() {
    #expect(Self.otherSignature.count == 566)
    #expect(!isValid(Self.otherSignature))
  }

  @Test func refusesAChangedSignature() {
    for index in Self.signature.indices where !Self.unsigned.contains(index) {
      for change: UInt8 in [0x01, 0x80, 0xFF] {
        var signature = Self.signature
        signature[index] ^= change
        #expect(!isValid(signature), "\(index), \(change)")
      }
    }
  }

  @Test func refusesWrongSizes() {
    for place in Self.sizes {
      let real = Int(Self.signature[place]) << 8 | Int(Self.signature[place + 1])
      for size in [0, 1, real - 1, real + 1, 0x7FFF, 0x8000, 0xFFFF] {
        var signature = Self.signature
        signature[place] = UInt8(size >> 8)
        signature[place + 1] = UInt8(size & 0xFF)
        #expect(!isValid(signature), "\(size) at \(place)")
      }
    }
  }

  @Test func refusesACutOrLongerSignature() {
    for count in 0..<Self.signature.count {
      #expect(!isValid(Self.signature.prefix(count)), "\(count)")
      // Cut, but with a header that says so.
      guard count >= 3 else { continue }
      #expect(!isValid(Data([0x89, UInt8((count - 3) >> 8), UInt8((count - 3) & 0xFF)]) + Self.signature[3..<count]), "\(count)")
    }
    #expect(!isValid(Self.signature + Data([0])))
    #expect(!isValid(Self.signature + Self.signature))
    #expect(!isValid(Data(Self.signature.base64EncodedString().utf8)))
  }

  @Test func refusesRandomBytes() {
    #expect(!isValid(Data(), Data()))
    for _ in 0..<2000 {
      let bytes = Data((0..<Int.random(in: 0..<700)).map { _ in UInt8.random(in: 0...255) })
      #expect(!isValid(bytes), "\(bytes.base64EncodedString())")
      // With a header that fits, so more of it is read.
      let start = Data([0x89, UInt8((bytes.count + 4) >> 8), UInt8((bytes.count + 4) & 0xFF), 4, 0, 1, 10])
      #expect(!isValid(start + bytes), "\(bytes.base64EncodedString())")
    }
  }

  // MARK: Files from github.com/yt-dlp/yt-dlp/releases

  /// SHA2-256SUMS of 2026.12.12.
  private static let sums = Data(
    """
    64dc23fcd1838b1c085d20b4e60c63add7d8847f93348f58f28dc91ddf9a07cf  yt-dlp
    4ecf269cf8d492df9a1e5c8b52658a2b531bb18cb7739045229707fa3d8c76b6  yt-dlp.exe
    8376e3b29d340851a8e17fe1d061dc78c9e9ff137f0e3bc21581105039acec25  yt-dlp.tar.gz
    3d672ebda85418e572033f6239c9f93f1c93b0db4f85460a84e62333e3e2a229  yt-dlp_arm64.exe
    57fb976d662123be366065e364f0f4a8924007c2988c7b1ca3b309201333cc7a  yt-dlp_linux
    37490532c844b62736f0625b355ef7af7f9006ffc7a7fcb51a4a0edd07294367  yt-dlp_linux.zip
    13bfe554bc33a4c476a57f95484ddc3003a67d57381002ce2193005b84cbb81a  yt-dlp_linux_aarch64
    e8d0d7891d24b558aa8d99bcd159b0bc9673c07c85c3fb3ba492df8ebae08d16  yt-dlp_linux_aarch64.zip
    ae920825cc2b69037fc362721f50d004a197aafd9a6ed06fe2ef6e7dc0920c72  yt-dlp_linux_armv7l.zip
    1f5896e8d8f6a29c97ce1b9831923284cbe852d086a52b9d7286065e5bbed619  yt-dlp_macos
    29148ce37b511c90c7df1972b0c42746b20eef22dfc307224a1364ca3b5e1991  yt-dlp_macos.zip
    ef3fa2279d4376927febe79aecae088d51b5ee45497c026f7cde650d3f0afbdc  yt-dlp_musllinux
    89b0837c112fc0edce8a4974a908b962215f3e5b4af0a168429203e4a26435e1  yt-dlp_musllinux.zip
    d9378bb91b2c318c166a5779cddc18a2e388652d8153d651726153e2635cbc7e  yt-dlp_musllinux_aarch64
    b440102989ccded30b1bcad18d29f5cec521c1f03af9abeb5480090e254f2d31  yt-dlp_musllinux_aarch64.zip
    838224680e56894d2873fad6441c29a6f52641d96f7ecfd03dd3c799be53a9d7  yt-dlp_win.zip
    90c1380673d50cf1e5d864328e04036c2199d08ea4205a165ddb386fa9364e1f  yt-dlp_win_arm64.zip
    20159f662f2f3b7a3d5571df665a67bb3364aef3a356874d83cb218e93671c2d  yt-dlp_win_x86.zip
    297e4b4e86a1b7fe35c154b1391e99bca7e3025b7dd96afa9fca794389acc863  yt-dlp_x86.exe

    """.utf8)

  /// SHA2-256SUMS.sig of 2026.12.12.
  private static let signature = Data(
    base64Encoded: """
      iQIzBAABCgAdFiEErAy75oSNaoc0ZK9OV89lkztadYEFAmsd47oACgkQV89lkztadYFNrBAAmqy5zo+oXzIkxxFNiABQ80HRJLh9IgrVGuwjBKNH9Tkyd7eqPxJMAx8Y+Y\
      708T/j4CeNB+M3R8YAOOVzUj1MN6BAQY4OrcwprX2dzxTL7zWqMHY2M6Zz5A+sf27bc3EMDLrI7Kc1yACFHr1j1dWXGl/yxhMlvncwHRhpOd7jAVP2Lz0HUxwLsW6i12dV\
      1vg+Ep7bfSD0XR6IEMocMFchIaEvaih9G9L3DnWonQU88Yhq73q5/WACao7jsfvoGjrJ0usAvAWNq8ph7L4s40RjZtdVzpo8q3AKxbktEMvJiusahaEtGFU9/EQcKUv13Y\
      zFiQRYNgiywQx0iufdvIy5k5fOYL+TXiyMuc3lIVZ60uU9yVgLxc83dU3rZG0KWLl2WqZn9VJNK5FW26dYtJh4QohFi+1qtQbmSVnUXvHoB296dPUaialRRL5duIju2qfi\
      zJV9PvXdlCKCidbrkByRD4wUC9mcwBVRrXdy6kSNj5xiQd5tSkF7SqMM75hu6csjaQaBW2OK9ut5q0SrPluD2lQ+cTjfXlQlTRheUSDWr/ILsOg4rAqmw/lkrJJpBpTjCm\
      WyH7g1iA55sVRCfnXzaC1Y9vld9/1nFY1Cf4BJ3U+fnrdBCYe77HDjJcfHjH/FIuUsKeCe3pCwuKFvoObDc++aEhq3fDUNDTUGV5Lxrfk=
      """)!

  /// SHA2-256SUMS.sig of 2026.12.06.
  private static let otherSignature = Data(
    base64Encoded: """
      iQIzBAABCgAdFiEErAy75oSNaoc0ZK9OV89lkztadYEFAmsUtZEACgkQV89lkztadYG9cA/9EfvJ/cHOyyII5HlI7TCGvwmFbkkeIGXuBmroWZ7x4t/aKj7PgQjjV1uRkB\
      ++YKjLnK5Zs16cjWjcPC9wG/IX9qPMu5o/dMBSE6/UePL4oHgW6hJ8eYV7Uimy6fWFCZqwrU+6IXZPUz5PaSbRrrLFZJjLQ3VMlcql58QyFNhOnv+T1HHCUzPiAnXqaGdK\
      viDfwvBVSt7q8V6OJw6oTDMvNdFrVT337tvEYXXN6Jjj5atawQ+0fpFYb/DuVoI7f6d8/rAvSfzriRJ345SvyhLRgH6MweQFHEFZ9TuNdpIpQdgKEVoS6cROWJSGOBqt2U\
      CIBrtXUncMXiZmdQlF+QkXag2pnXVmKvOBO16eXVcqmur3Sjh8olDpDoUHjSDA7QiRVnUEeGUtjBz33f0iC6rgnHj4ZW3iuDsUppuTBGBzOuvwYQwEpm9wgx1d0Pzzae6Z\
      02LYQdgY2yOwDU2hAm8j2oNxLypPYXjIcqAAsWV9wTom/0xQKwARy1rybwSLiLhzjhy3t0YcVPAMfqXem4FK01r/arEso3RHAkt+5pI71duXTGfMmm5jgsR8byhWW+J1EG\
      TyaHwRjRPzR7ckVQ1EoeKtUMFEPEzXUPx25CqSJMNS1QTe3pKXrGZ3m6TZESPlhueiEekGwx3kah77COqLiw8FIz/pGkd7f2NBIdafDag=
      """)!
}
