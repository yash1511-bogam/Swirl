#if os(Android)
import Android
#else
import CLinux
import Glibc
#endif
import Foundation

/// One of the device's network interfaces. On Android, what a socket is bound to is the network the interface belongs to,
/// which Kotlin names with `Network.getNetworkHandle()`. Apple's systems and Linux use the interface itself.
public struct NWInterface: Hashable, Sendable, CustomDebugStringConvertible {
  public enum InterfaceType: Hashable, Sendable {
    case other, wifi, cellular, wiredEthernet, loopback
  }

  public let name: String
  public let index: Int
  public let type: InterfaceType
  /// The handle of the network it belongs to, or 0 when that isn't known. Without one, nothing can be bound to it on Android.
  public let networkHandle: UInt64

  public init(name: String, index: Int, type: InterfaceType, networkHandle: UInt64) {
    self.name = name
    self.index = index
    self.type = type
    self.networkHandle = networkHandle
  }

  public var debugDescription: String { name }

  /// Binds a socket to it, so that the socket uses no other way. Returns 0, or why it couldn't, and then the socket must not
  /// be used.
  func bind(socket fd: Int32) -> Int32 {
    #if os(Android)
    return AndroidNetwork.bind(fd, to: self)
    #else
    return LinuxNetwork.bind(fd, to: self)
    #endif
  }
}

#if os(Android)
/// Android's calls for using one network and no other. They're in libandroid.so, which nothing else links, so they're looked
/// up when first needed. Where they're missing, nothing is bound and nothing goes out: that's never a reason to use another network.
public enum AndroidNetwork {
  private typealias Bind = @convention(c) (UInt64, Int32) -> Int32
  private typealias LookUp = @convention(c) (
    UInt64, UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafePointer<addrinfo>?, UnsafeMutablePointer<UnsafeMutablePointer<addrinfo>?>?
  ) -> Int32

  private struct Calls: @unchecked Sendable {
    let bind: Bind
    let lookUp: LookUp
  }

  private static let calls: Calls? = {
    guard let library = dlopen("libandroid.so", RTLD_NOW), let bind = dlsym(library, "android_setsocknetwork"),
      let lookUp = dlsym(library, "android_getaddrinfofornetwork")
    else { return nil }
    return Calls(bind: unsafeBitCast(bind, to: Bind.self), lookUp: unsafeBitCast(lookUp, to: LookUp.self))
  }()

  /// Whether this system has the calls.
  public static var isAvailable: Bool { calls != nil }

  /// Binds a socket to the interface's network, so that it uses no other. Returns 0, or why it couldn't.
  public static func bind(_ fd: Int32, to interface: NWInterface) -> Int32 {
    guard let calls, interface.networkHandle != 0 else { return ENONET }
    return calls.bind(interface.networkHandle, fd) == 0 ? 0 : errno
  }

  /// `getaddrinfo` with the name servers of the interface's network, and never with any other's.
  public static func getaddrinfo(
    _ name: String, _ service: String, _ hints: UnsafePointer<addrinfo>, _ result: UnsafeMutablePointer<UnsafeMutablePointer<addrinfo>?>,
    on interface: NWInterface
  ) -> Int32 {
    guard let calls, interface.networkHandle != 0 else { return EAI_FAIL }
    return name.withCString { name in service.withCString { service in calls.lookUp(interface.networkHandle, name, service, hints, result) } }
  }
}
#else
/// Linux's way of using one interface and no other: the socket is bound to the interface itself (SO_BINDTODEVICE), which
/// processes without special rights may do from Linux 5.7 on. Names are asked of the system's name servers through that
/// interface only (`LinuxNameLookup`), because the system's own lookup can't be bound.
public enum LinuxNetwork {
  /// Binds a socket to the interface, so that it uses no other. Returns 0, or why it couldn't.
  public static func bind(_ fd: Int32, to interface: NWInterface) -> Int32 { bind(fd, toDevice: interface.name) }

  /// The same by the interface's name, such as `wg0`.
  public static func bind(_ fd: Int32, toDevice name: String) -> Int32 {
    guard !name.isEmpty, name.utf8.count < 16, !name.contains("/") else { return ENODEV }
    return swirl_bind_to_device(fd, name)
  }
}

extension Int32 {
  /// glibc keeps the kinds of socket in an enumeration of their own where other systems have numbers, so that
  /// `Int32(SOCK_STREAM)` says the same everywhere.
  public init(_ kind: __socket_type) { self.init(bitPattern: kind.rawValue) }
}
#endif
