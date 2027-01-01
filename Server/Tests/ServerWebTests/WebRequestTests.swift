import Crypto
import Foundation
import Testing

@testable import ServerWeb

@Suite("What every request to the web port has to be")
struct WebRulesTests {
  static let rules = WebRules(hosts: WebRules.hosts(names: ["NAS.local", "192.168.1.5", "fd00::1"], ports: [7444]))

  static func headers(host: String? = "nas.local:7444", origin: String? = nil, site: String? = nil, type: String? = nil) -> [String: String] {
    var headers: [String: String] = [:]
    headers["host"] = host
    headers["origin"] = origin
    headers["sec-fetch-site"] = site
    headers["content-type"] = type
    return headers
  }

  @Test("The server's names and addresses with the port, as browsers send them")
  func hosts() {
    #expect(WebRules.hosts(names: ["NAS.local", "192.168.1.5", "fd00::1"], ports: [7444]) == ["nas.local:7444", "192.168.1.5:7444", "[fd00::1]:7444"])
    // Browsers leave out 443.
    #expect(WebRules.hosts(names: ["nas.example.org"], ports: [443]) == ["nas.example.org:443", "nas.example.org"])
    #expect(WebRules.hosts(names: ["", String(repeating: "a", count: 254)], ports: [7444]).isEmpty)
  }

  @Test("Only the server's own Host gets anything, which DNS rebinding can't give")
  func host() {
    #expect(Self.rules.check(method: "GET", headers: Self.headers()) == .allowed(host: "nas.local:7444"))
    #expect(Self.rules.check(method: "GET", headers: Self.headers(host: "NAS.LOCAL:7444")) == .allowed(host: "nas.local:7444"))
    #expect(Self.rules.check(method: "GET", headers: Self.headers(host: "[fd00::1]:7444")) == .allowed(host: "[fd00::1]:7444"))
    for host in [nil, "", "evil.example:7444", "nas.local", "nas.local:7443", "nas.local:7444, evil.example:7444", "192.168.1.5"] {
      #expect(Self.rules.check(method: "GET", headers: Self.headers(host: host)) == .refused(.host))
    }
  }

  @Test("Reading may come from a link; the socket and changes only from the page")
  func origin() {
    let page = "https://nas.local:7444"
    #expect(Self.rules.check(method: "HEAD", headers: Self.headers(site: "cross-site")) == .allowed(host: "nas.local:7444"))
    #expect(Self.rules.check(method: "GET", headers: Self.headers(), isUpgrade: true) == .refused(.origin))
    #expect(Self.rules.check(method: "GET", headers: Self.headers(origin: page), isUpgrade: true) == .allowed(host: "nas.local:7444"))
    #expect(Self.rules.check(method: "GET", headers: Self.headers(origin: page, site: "same-site"), isUpgrade: true) == .refused(.origin))
    let json = "application/json"
    #expect(Self.rules.check(method: "POST", headers: Self.headers(origin: page, site: "same-origin", type: json)) == .allowed(host: "nas.local:7444"))
    #expect(Self.rules.check(method: "POST", headers: Self.headers(origin: page, type: "Application/JSON; charset=utf-8")) == .allowed(host: "nas.local:7444"))
    #expect(Self.rules.check(method: "POST", headers: Self.headers(type: json)) == .refused(.origin))
    #expect(Self.rules.check(method: "POST", headers: Self.headers(origin: "http://nas.local:7444", type: json)) == .refused(.origin))
    #expect(Self.rules.check(method: "POST", headers: Self.headers(origin: "https://evil.example", type: json)) == .refused(.origin))
    #expect(Self.rules.check(method: "POST", headers: Self.headers(origin: page, site: "cross-site", type: json)) == .refused(.origin))
    #expect(Self.rules.check(method: "POST", headers: Self.headers(origin: page, site: "none", type: json)) == .refused(.origin))
    for type in [nil, "text/plain", "application/x-www-form-urlencoded", "multipart/form-data; boundary=x", "application/jsonx"] {
      #expect(Self.rules.check(method: "POST", headers: Self.headers(origin: page, type: type)) == .refused(.type))
    }
  }

  @Test("OPTIONS and the methods the page never uses are refused")
  func methods() {
    for method in ["OPTIONS", "PUT", "DELETE", "PATCH", "TRACE", "CONNECT"] {
      #expect(Self.rules.check(method: method, headers: Self.headers(origin: "https://nas.local:7444", type: "application/json")) == .refused(.method))
    }
  }

  @Test("Bodies have one length of at most 64 KB, never chunks")
  func bodies() {
    #expect(WebRules.body([:]) == .none)
    #expect(WebRules.body(["content-length": "0"]) == .none)
    #expect(WebRules.body(["content-length": "12"]) == .length(12))
    #expect(WebRules.body(["content-length": "65536"]) == .length(65_536))
    #expect(WebRules.body(["content-length": "65537"]) == .tooLarge)
    #expect(WebRules.body(["content-length": "99999999999"]) == .tooLarge)
    for length in ["", "-1", "+5", "1e3", "12, 12", " 12", "0x10", "1234567890123"] {
      #expect(WebRules.body(["content-length": length]) == .invalid)
    }
    #expect(WebRules.body(["transfer-encoding": "chunked"]) == .invalid)
    #expect(WebRules.body(["transfer-encoding": "chunked", "content-length": "5"]) == .invalid)
  }

  @Test("Connections stay open unless the browser says otherwise")
  func keepAlive() {
    #expect(WebRules.keepsOpen([:]))
    #expect(WebRules.keepsOpen(["connection": "keep-alive"]))
    #expect(!WebRules.keepsOpen(["connection": "close"]))
    #expect(!WebRules.keepsOpen(["connection": "Keep-Alive, Close"]))
  }

  @Test("A passkey's relying party is the Host's name, which can't be an address")
  func names() {
    #expect(WebRules.name(of: "nas.local:7444") == "nas.local")
    #expect(WebRules.name(of: "nas.example.org") == "nas.example.org")
    #expect(WebRules.isName("nas.local:7444"))
    #expect(WebRules.isName("1.2.3.4.example:7444"))
    #expect(!WebRules.isName("192.168.1.5:7444"))
    #expect(!WebRules.isName("[fd00::1]:7444"))
    #expect(!WebRules.isName(":7444"))
  }
}

@Suite("The session's cookie")
struct WebCookieTests {
  @Test("A token is 32 random bytes in base64url")
  func tokens() {
    let first = WebCookie.token(), second = WebCookie.token()
    #expect(first.utf8.count == 43)
    #expect(first != second)
    #expect(Base64URL.decode(first)?.count == 32)
    #expect(WebCookie.hash(first) == Data(SHA256.hash(data: Data(first.utf8))))
    #expect(WebCookie.hash(first).count == 32)
  }

  @Test("Set-Cookie: only for this server's pages, over HTTPS, never for scripts or other sites")
  func header() {
    let token = String(repeating: "A", count: 43)
    #expect(WebCookie.header(token, maxAge: 3_600) == "__Host-swirl=\(token); Path=/; Secure; HttpOnly; SameSite=Strict; Max-Age=3600")
    #expect(WebCookie.header(token, maxAge: -5).hasSuffix("Max-Age=0"))
    #expect(WebCookie.expired == "__Host-swirl=; Path=/; Secure; HttpOnly; SameSite=Strict; Max-Age=0")
  }

  @Test("The token is found among other cookies, and only one that can be the server's")
  func reading() {
    let token = WebCookie.token()
    #expect(WebCookie.token(in: "__Host-swirl=\(token)") == token)
    #expect(WebCookie.token(in: "theme=dark; __Host-swirl=\(token); lang=de") == token)
    #expect(WebCookie.token(in: " __Host-swirl = \(token) ") == token)
    #expect(WebCookie.token(in: "__Host-swirl=short; __Host-swirl=\(token)") == token)
    for header in [nil, "", "__Host-swirl=", "__host-swirl=\(token)", "swirl=\(token)", "__Host-swirl=\(token)x", "__Host-swirl=\(String(token.dropLast()))!"] {
      #expect(WebCookie.token(in: header) == nil)
    }
    #expect(WebCookie.token(in: String(repeating: "a=b; ", count: 2_000) + "__Host-swirl=\(token)") == nil)
  }

  @Test("A session ends 7 days after its last use, and 30 days after signing in at the latest")
  func ending() {
    let start = Date(timeIntervalSince1970: 1_767_225_600)
    let day: TimeInterval = 24 * 3600
    #expect(WebSessionTime.end(created: start, used: start) == start.addingTimeInterval(7 * day))
    #expect(WebSessionTime.end(created: start, used: start.addingTimeInterval(day)) == start.addingTimeInterval(8 * day))
    #expect(WebSessionTime.end(created: start, used: start.addingTimeInterval(29 * day)) == start.addingTimeInterval(30 * day))
    #expect(WebSessionTime.maxAge(created: start, used: start, now: start.addingTimeInterval(day)) == Int(6 * day))
    #expect(WebSessionTime.maxAge(created: start, used: start, now: start.addingTimeInterval(8 * day)) == 0)
  }
}

@Suite("The sign-ins on the disk")
struct WebSealTests {
  static let key = Data(repeating: 7, count: 32)

  @Test("What's sealed opens with its key only")
  func sealing() throws {
    let plain = Data("{\"devices\":[]}".utf8)
    let sealed = try WebSeal.seal(plain, with: Self.key)
    #expect(try WebSeal.open(sealed, with: Self.key) == plain)
    #expect(sealed.range(of: plain) == nil)
    #expect(throws: WebSeal.Failure.otherKey) { try WebSeal.open(sealed, with: Data(repeating: 8, count: 32)) }
    var changed = sealed
    changed[changed.count - 1] ^= 1
    #expect(throws: WebSeal.Failure.otherKey) { try WebSeal.open(changed, with: Self.key) }
    #expect(throws: WebSeal.Failure.damaged) { try WebSeal.open(sealed.prefix(20), with: Self.key) }
    #expect(throws: WebSeal.Failure.damaged) { try WebSeal.open(Data("not sealed at all, but long enough to be".utf8), with: Self.key) }
  }
}
