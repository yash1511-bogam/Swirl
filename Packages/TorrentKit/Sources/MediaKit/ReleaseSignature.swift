#if os(Android) || os(Linux)
import Crypto
import CryptoExtras
#else
import CryptoKit
import Security
#endif
import Foundation

/// Checks that a file of a yt-dlp release was signed by yt-dlp. A checksum from the same place as the download only shows
/// that it arrived whole. The key is part of the app, so whoever changes a release can't bring their own.
///
/// This reads just the one kind of OpenPGP signature that yt-dlp makes: a single one of version 4, in a file of its own,
/// with RSA and SHA-512. Anything else is refused. See RFC 9580, sections 4.2 and 5.2.3.
enum ReleaseSignature {
  /// "Simon Sawicki (yt-dlp signing key)", RSA with 4096 bits, as PKCS #1. It signs releases itself, without a subkey.
  /// From https://github.com/yt-dlp/yt-dlp/blob/master/public.key, with this fingerprint:
  /// AC0C BBE6 848D 6A87 3464  AF4E 57CF 6593 3B5A 7581
  static let key = Data(
    base64Encoded: """
      MIICCgKCAgEA9Kxfc4xjwLdLYZbeQtXm83HAFV+zW9b/nqkI5PlhGXUxE1QoN1gDOZ4AK5R3Zv32as1IDvqQGKwetBinoO331A3/ktFxShGXXkS2HgGqqioUom1WpQ47\
      zgTs7bt1utOxyxE0AKgO8Ez7iLdlqpqS+tDSHMq9uy8apoHTd5jb2doizvmz9Jykfwvj4BPR+MrcsA2tdszMej5mQp1Tjjrul2RBZnVMcXUPXxQ6nfS3ASmNiwznEmKN\
      bGmNGFomVh7c1aGbtZDs450uRY6v8gRySyJgx+6TcR5u7Pz52rq6ZkBbQxa7pLftpYQ56SlJhq/yP9yB6h/1/vZz6EuLoqkOR6W5QfASvuFn6WohIO+S577jj32SDymM\
      l2v9AO0KIzMIDqw/PKM0/lQpCpJCfoo12e4BzY5nAWlHSiu3wyBDmCOty8nOkFpBkE4oBX30lF1hwwjvWlzYT93o6hVoBjLQlLK25HCZFrlmO6uQEcv9OR20jNyuA1PX\
      qrZ8ZoldVkPJ17iPSYCUEb4eT05J8uS7cas3Jqr1jvU4xwW67NeATxDvX3F8Si/whQW81w0r7wIAK3aqpTKJ3EP8onE5Xy+qsyfBChYqlteEDE3QJ+krrmU6HVwk4iJ8\
      KE+1o47hTyinb3x9Rj+G56nc058y8QkgyBLX8nz7CF/vRiOyZJP82Y0CAwEAAQ==
      """)!
  private static let keySize = 512

  static func isValid(_ signature: Data, for document: Data) -> Bool {
    // The header says that a signature follows, and that it's all there is.
    var reader = Reader(rest: [UInt8](signature)[...])
    guard reader.take(1) == [0x89], let size = reader.number(), size == reader.rest.count else { return false }
    let packet = reader.rest

    // Version 4, for the bytes of a file, with RSA and SHA-512. Then come details, such as the date. The second set of them
    // isn't signed, so nothing may depend on what it says.
    guard reader.take(4) == [4, 0, 1, 10], let details = reader.number(), reader.take(details) != nil,
      let unsigned = reader.number(), reader.take(unsigned) != nil,
      let start = reader.take(2), let bits = reader.number()
    else { return false }

    // The rest is one large number, written without zeros in front.
    let value = reader.rest
    guard let first = value.first, first != 0, value.count <= keySize, bits == value.count * 8 - first.leadingZeroBitCount else { return false }

    // What's signed is the document, the signature up to the end of the signed details, and how long that part is.
    let signed = packet.prefix(6 + details)
    var hash = SHA512()
    hash.update(data: document)
    hash.update(data: signed)
    hash.update(data: [4, 0xFF] + (0..<4).reversed().map { UInt8(truncatingIfNeeded: signed.count >> ($0 * 8)) })
    let digest = hash.finalize()
    return digest.starts(with: start) && isSigned(digest, Data(count: keySize - value.count) + value)
  }

  /// Whether a signature was made when a version came out, or later. The list it's for doesn't name its version, so an older
  /// release, with mistakes that are known by now, could otherwise be passed off as a new one.
  /// - Parameter version: A date, such as "2026.12.12".
  static func isRecent(_ signature: Data, for version: String) -> Bool {
    let parts = version.split(separator: ".").prefix(3).compactMap { Int($0) }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .gmt
    guard parts.count == 3, let made = date(of: signature),
      let released = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    else { return false }
    // Somewhere on Earth it's still the day before.
    return made >= released.addingTimeInterval(-86_400)
  }

  /// When it was made, from the details that are signed.
  private static func date(of signature: Data) -> Date? {
    var reader = Reader(rest: [UInt8](signature)[...])
    guard reader.take(3) != nil, reader.take(4) != nil, let size = reader.number(), let details = reader.take(size) else { return nil }
    var parts = Reader(rest: details)
    while let length = parts.take(1)?.first {
      // All of them are short, and a long one begins with a number this large.
      guard length < 192, let part = parts.take(Int(length)), let kind = part.first else { return nil }
      if kind & 0x7F == 2, part.count == 5 { return Date(timeIntervalSince1970: part.dropFirst().reduce(0) { $0 * 256 + Double($1) }) }
    }
    return nil
  }

  private static func isSigned(_ digest: SHA512.Digest, _ signature: Data) -> Bool {
    #if os(Android) || os(Linux)
    guard let key = try? _RSA.Signing.PublicKey(derRepresentation: Self.key) else { return false }
    return key.isValidSignature(_RSA.Signing.RSASignature(rawRepresentation: signature), for: digest, padding: .insecurePKCS1v1_5)
    #else
    let kind = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary
    guard let key = SecKeyCreateWithData(Self.key as CFData, kind, nil) else { return false }
    return SecKeyVerifySignature(key, .rsaSignatureDigestPKCS1v15SHA512, Data(digest) as CFData, signature as CFData, nil)
    #endif
  }

  /// Takes bytes from the front, and nothing when there aren't enough left.
  private struct Reader {
    var rest: ArraySlice<UInt8>

    mutating func take(_ count: Int) -> ArraySlice<UInt8>? {
      guard count <= rest.count else { return nil }
      defer { rest = rest.dropFirst(count) }
      return rest.prefix(count)
    }

    /// All numbers here have two bytes, so they're never negative or too large to add to.
    mutating func number() -> Int? { take(2).map { $0.reduce(0) { $0 << 8 | Int($1) } } }
  }
}
