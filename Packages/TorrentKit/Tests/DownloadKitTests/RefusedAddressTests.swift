import Foundation
import Testing

@testable import DownloadKit

/// A network can refuse public addresses too, such as those a blocklist names for web seeds. It's asked about every
/// address, written in numbers or looked up, before every request and after every redirect, and about where a connection
/// went.
@Suite("Refused addresses")
struct RefusedAddressTests {
  private let addresses = AddressGuard(network: Refusing())

  @Test func anAddressInNumbersIsRefused() async throws {
    await #expect(throws: DownloadError.network(reason: Refusing.reason)) {
      _ = try await addresses.check(try #require(URL(string: "http://8.8.8.8/file")), allowsLocal: false)
    }
    _ = try await addresses.check(try #require(URL(string: "http://9.9.9.9/file")), allowsLocal: false)
    // However the link writes the number, the list is asked about the address in its usual form.
    await #expect(throws: DownloadError.network(reason: Refusing.reason)) {
      _ = try await addresses.check(try #require(URL(string: "http://134744072/file")), allowsLocal: false)
    }
  }

  @Test func aNameThatLeadsToOneIsRefused() async throws {
    await #expect(throws: DownloadError.network(reason: Refusing.reason)) {
      _ = try await addresses.check(try #require(URL(string: "https://listed.test/file")), allowsLocal: false)
    }
    // One of several is enough, because the system may take any of them.
    await #expect(throws: DownloadError.network(reason: Refusing.reason)) {
      _ = try await addresses.check(try #require(URL(string: "http://mixed.test/file")), allowsLocal: false)
    }
    _ = try await addresses.check(try #require(URL(string: "http://fine.test/file")), allowsLocal: false)
  }

  @Test func theAddressAConnectionWentToIsCheckedToo() throws {
    #expect(throws: DownloadError.network(reason: Refusing.reason)) { try addresses.checkPeer("8.8.8.8", of: "fine.test", allowsLocal: false) }
    try addresses.checkPeer("9.9.9.9", of: "fine.test", allowsLocal: false)
    // Addresses in the same network are still only for what the person typed.
    #expect(throws: DownloadError.localAddress(host: "fine.test")) { try addresses.checkPeer("10.0.0.7", of: "fine.test", allowsLocal: false) }
    try addresses.checkPeer("10.0.0.7", of: "nas.local", allowsLocal: true)
  }
}

/// Connects straight to servers, and refuses the addresses of one network as a blocklist would.
private struct Refusing: DownloadNetwork {
  static let reason = "This address is on a blocklist."
  let names: [String: [String]] = ["listed.test": ["8.8.8.8"], "mixed.test": ["9.9.9.9", "8.8.8.9"], "fine.test": ["9.9.9.9"]]

  func makeSession(configuration: @escaping @Sendable () -> URLSessionConfiguration, delegate: any URLSessionDelegate & Sendable) -> any DownloadSession {
    FixedDownloadSession(URLSession(configuration: configuration(), delegate: delegate, delegateQueue: nil))
  }
  func addresses(of host: String) async throws -> [String]? { names[host] ?? [] }
  var connectsDirectly: Bool { true }
  func deviceAddresses() -> [String] { [] }
  func refusal(of address: String) -> String? { address.hasPrefix("8.8.8.") ? Self.reason : nil }
}
