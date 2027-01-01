import Foundation

/// The rules for the web page that a server offers to browsers. A website that someone has open in the same home
/// network must not be able to send commands to the server, neither from its own page (cross-site requests) nor by giving its
/// own name to the server's address (DNS rebinding). Remote control itself can't be reached from a browser at all: it needs a
/// client certificate and its own protocol name in TLS.
public enum WebGuard {
  /// Whether a request may be answered.
  /// - Parameters:
  ///   - method: The HTTP method.
  ///   - host: The Host header, which has to name the server itself, such as "192.168.1.5:7443" or "mac-mini.local:7443".
  ///   - origin: The Origin header. Everything that changes something has to come from the server's own page.
  ///   - fetchSite: The Sec-Fetch-Site header, which browsers send to say where a request comes from.
  ///   - hosts: The server's own addresses and names, with their ports.
  public static func allows(method: String, host: String?, origin: String?, fetchSite: String?, hosts: Set<String>) -> Bool {
    guard let host = host?.lowercased(), hosts.contains(where: { $0.lowercased() == host }) else { return false }
    switch method.uppercased() {
    case "GET", "HEAD":
      // Reading may come from a link, but not from another website's page.
      return fetchSite.map { ["same-origin", "none"].contains($0.lowercased()) } ?? true
    case "OPTIONS":
      // No other website gets permission for anything, so there's nothing to ask for.
      return false
    default:
      guard let origin = origin?.lowercased(), origin == "https://" + host else { return false }
      return fetchSite.map { $0.lowercased() == "same-origin" } ?? true
    }
  }

  /// Headers for every answer: nothing for other origins (there's never an Access-Control-Allow-Origin), no frames, no guessing of
  /// types, no referrers and no caches.
  public static let headers: [String: String] = [
    "Content-Security-Policy": "default-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'",
    "X-Content-Type-Options": "nosniff", "Referrer-Policy": "no-referrer", "Cross-Origin-Resource-Policy": "same-origin",
    "Cross-Origin-Opener-Policy": "same-origin", "Cache-Control": "no-store",
  ]

  /// The web page's own policy (Docs/REMOTE.md, "Headers"), for an answer to `host`, the Host header that `allows` accepted:
  /// only the page's own files and its socket, no inline code, Trusted Types for whatever turns text into code, and no frames.
  /// Without a host, such as for a request that was refused before its Host was known, the socket isn't named.
  public static func pagePolicy(host: String?) -> String {
    let socket = host.map { " wss://\($0)" } ?? ""
    return "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self'; media-src 'self'; font-src 'self'; "
      + "connect-src 'self'\(socket); manifest-src 'self'; worker-src 'self'; form-action 'none'; frame-ancestors 'none'; "
      + "base-uri 'none'; require-trusted-types-for 'script'; trusted-types swirl"
  }

  /// Every header of the web page's answers but `Cache-Control`, which depends on what's answered: `headers` with the page's
  /// policy in place of their own, frames forbidden, HTTPS for a year, and no camera, microphone, place, USB or payments,
  /// only passkeys for the page itself.
  public static func pageHeaders(host: String?) -> [String: String] {
    var result = headers
    result["Cache-Control"] = nil
    result["Content-Security-Policy"] = pagePolicy(host: host)
    result["X-Frame-Options"] = "DENY"
    result["Strict-Transport-Security"] = "max-age=31536000"
    result["Permissions-Policy"] =
      "camera=(), microphone=(), geolocation=(), usb=(), payment=(), publickey-credentials-get=(self), publickey-credentials-create=(self)"
    return result
  }
}
