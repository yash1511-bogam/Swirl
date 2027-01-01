import Foundation

/// The certificate authorities that Swirl's own TLS trusts (`TLSStream`, on Android and Linux): the system's, as the other
/// connections there have them, curl's and URLSession's, and nothing else.
///
/// - Android: the file that the app writes from the system's certificates in Android's own store (`EngineOptions.kt`), which knows
///   the ones Android updates and the ones the person turned off. Without it, the system's folder, the one Android 14 and later
///   update first, without the ones the person turned off. Certificates the person added are never taken: Android trusts them only
///   for apps that ask for them in a network security configuration, and Swirl doesn't.
/// - Linux: OpenSSL's `SSL_CERT_FILE` and `SSL_CERT_DIR` when they're set, then URLSession's file, then the bundle where the usual
///   distributions keep it, and the folder of certificates where there's no bundle.
enum TLSAuthorities {
  /// Where certificates are read from. The first source that has any is used alone, and a final one even when it has none.
  struct Source: Sendable, Hashable {
    var files: [String] = []
    var folders: [String] = []
    /// A folder of certificates the person turned off, which are left out.
    var removed: String?
    /// Set by whoever runs Swirl, so that nothing else is tried when it has none.
    var isFinal = false
  }

  /// A system's bundle has about 200 KB, and one of Android's files a few.
  static let fileLimit = 4 << 20
  /// Files of a folder, and certificates in all.
  static let fileCountLimit = 2_000
  static let certificateLimit = 2_000
  /// One certificate in DER.
  static let certificateSize = 64 << 10

  /// Where Linux distributions keep their bundle: Debian, Ubuntu, Arch and Alpine; Fedora and RHEL; openSUSE; RHEL 7 and later;
  /// and Alpine and the BSDs.
  static let linuxBundles = [
    "/etc/ssl/certs/ca-certificates.crt", "/etc/pki/tls/certs/ca-bundle.crt", "/etc/ssl/ca-bundle.pem",
    "/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem", "/etc/ssl/cert.pem",
  ]

  /// The sources of this system, in order. `user` is Android's number of the person using the device (the app's uid / 100000).
  static func sources(environment: [String: String], android: Bool, user: Int = 0) -> [Source] {
    func value(_ name: String) -> String? { environment[name].flatMap { $0.isEmpty ? nil : $0 } }
    let urlSession = value("URLSessionCertificateAuthorityInfoFile")
    guard !android else {
      let removed = "/data/misc/user/\(max(user, 0))/cacerts-removed"
      // The app's file has the same certificates as the folders, so a file that can't be read leaves them.
      return (urlSession.map { [Source(files: [$0])] } ?? []) + [
        Source(folders: ["/apex/com.android.conscrypt/cacerts"], removed: removed), Source(folders: ["/system/etc/security/cacerts"], removed: removed),
      ]
    }
    var sources: [Source] = []
    let file = value("SSL_CERT_FILE"), folders = value("SSL_CERT_DIR")?.split(separator: ":").map(String.init) ?? []
    if file != nil || !folders.isEmpty { sources.append(Source(files: file.map { [$0] } ?? [], folders: folders, isFinal: true)) }
    if let urlSession { sources.append(Source(files: [urlSession], isFinal: true)) }
    sources += linuxBundles.map { Source(files: [$0]) }
    sources.append(Source(folders: ["/etc/ssl/certs"]))
    return sources
  }

  /// The certificates of the first source that has any, each once, in DER. `read` gives a file's bytes within `fileLimit`, and
  /// `list` the names in a folder.
  static func load(
    _ sources: [Source], read: (String) -> Data? = TLSAuthorities.read, list: (String) -> [String]? = TLSAuthorities.list
  ) -> [Data] {
    for source in sources {
      let found = certificates(of: source, read: read, list: list)
      if !found.isEmpty || source.isFinal { return found }
    }
    return []
  }

  static func certificates(of source: Source, read: (String) -> Data?, list: (String) -> [String]?) -> [Data] {
    var removed: Set<Data> = []
    if let folder = source.removed {
      for name in (list(folder) ?? []).sorted().prefix(fileCountLimit) {
        if let data = read(folder + "/" + name) { removed.formUnion(certificates(inPEM: data)) }
      }
    }
    var paths = source.files
    for folder in source.folders { paths += (list(folder) ?? []).sorted().prefix(fileCountLimit).map { folder + "/" + $0 } }
    var seen: Set<Data> = []
    var found: [Data] = []
    for path in paths.prefix(fileCountLimit) {
      guard let data = read(path) else { continue }
      for certificate in certificates(inPEM: data) where !removed.contains(certificate) && seen.insert(certificate).inserted {
        found.append(certificate)
        if found.count >= certificateLimit { return found }
      }
    }
    return found
  }

  /// The certificates in PEM text, each between its BEGIN and END lines, with any text around them, as Android's files have a
  /// description first. What doesn't decode, isn't DER's SEQUENCE or is too large is left out.
  static func certificates(inPEM data: Data) -> [Data] {
    let begin = "-----BEGIN CERTIFICATE-----", end = "-----END CERTIFICATE-----"
    let text = String(decoding: data.prefix(fileLimit), as: UTF8.self)
    var found: [Data] = []
    var rest = text[...]
    while found.count < certificateLimit, let opening = rest.range(of: begin) {
      guard let closing = rest.range(of: end, range: opening.upperBound..<rest.endIndex) else { break }
      let encoded = String(rest[opening.upperBound..<closing.lowerBound].filter { !$0.isWhitespace })
      rest = rest[closing.upperBound...]
      guard encoded.utf8.count <= certificateSize * 4 / 3 + 4, let der = Data(base64Encoded: encoded), der.count <= certificateSize, der.first == 0x30
      else { continue }
      found.append(der)
    }
    return found
  }

  /// A file's bytes, at most `fileLimit`: a larger one, a folder or one that can't be opened is nothing.
  static func read(_ path: String) -> Data? {
    guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
    defer { try? handle.close() }
    guard let data = try? handle.read(upToCount: fileLimit + 1), data.count <= fileLimit else { return nil }
    return data
  }

  static func list(_ folder: String) -> [String]? { try? FileManager.default.contentsOfDirectory(atPath: folder) }
}
