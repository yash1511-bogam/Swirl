#if os(Android)
import Android
#elseif os(Linux)
import CLinux
import Glibc
#else
import Darwin
#endif
import Foundation
import Network

/// The one interface a socket may use, bound at the socket itself: then nothing can leave another way, not even in the moment
/// before Swirl notices that the VPN went away.
public struct InterfaceBinding: Sendable, Hashable, CustomStringConvertible {
  public let interface: DeviceInterface
  #if !os(Android)
  /// What Network.framework binds with. Only the system's monitor hands these out, so one that was only read some other way
  /// has none, and then nothing that needs one connects.
  public let nwInterface: NWInterface?

  init(interface: DeviceInterface, nwInterface: NWInterface?) {
    self.interface = interface
    self.nwInterface = nwInterface
  }
  #else
  init(interface: DeviceInterface) { self.interface = interface }

  /// Android's network handle, in the stand-in's interface.
  public var nwInterface: NWInterface? {
    guard let handle = interface.networkHandle, handle != 0 else { return nil }
    return NWInterface(name: interface.name, index: interface.index, type: .other, networkHandle: UInt64(bitPattern: handle))
  }
  #endif

  public var name: String { interface.name }
  public var description: String { interface.name }

  /// The same interface with the same addresses. What the system says about it besides, such as which one is in use now,
  /// doesn't make it another: otherwise every change of the system's networks would close what's bound to it.
  public static func == (a: InterfaceBinding, b: InterfaceBinding) -> Bool {
    guard a.interface.name == b.interface.name, a.interface.index == b.interface.index, a.interface.networkHandle == b.interface.networkHandle,
      Set(a.interface.addresses) == Set(b.interface.addresses)
    else { return false }
    #if os(Android)
    return true
    #else
    return (a.nwInterface == nil) == (b.nwInterface == nil)
    #endif
  }

  public func hash(into hasher: inout Hasher) {
    hasher.combine(interface.name)
    hasher.combine(interface.index)
    hasher.combine(interface.networkHandle)
  }

  /// Binds a Network.framework connection or listener. False when it can't be, and then it must not be started.
  @discardableResult
  public func apply(to parameters: NWParameters) -> Bool {
    guard let nwInterface else { return false }
    parameters.requiredInterface = nwInterface
    return true
  }

  /// Binds a BSD socket of either kind of address, before it connects or sends. Returns 0, or why it couldn't be bound, and
  /// then the socket must not be used.
  public func bind(socket fd: Int32, family: NumericAddress.Family) -> Int32 {
    #if os(Android)
    guard let nwInterface else { return ENONET }
    return AndroidNetwork.bind(fd, to: nwInterface)
    #elseif os(Linux)
    // The number changes when a tunnel is made again. One that isn't the interface's anymore binds to nothing. Linux binds
    // by the name, for either kind of address.
    let index = if_nametoindex(interface.name)
    guard index != 0, Int(index) == interface.index else { return ENXIO }
    return LinuxNetwork.bind(fd, toDevice: interface.name)
    #else
    // The number changes when a tunnel is made again. One that isn't the interface's anymore binds to nothing.
    var index = if_nametoindex(interface.name)
    guard index != 0, Int(index) == interface.index else { return ENXIO }
    let level = family == .ipv4 ? Int32(IPPROTO_IP) : Int32(IPPROTO_IPV6)
    let option = family == .ipv4 ? IP_BOUND_IF : IPV6_BOUND_IF
    return setsockopt(fd, level, option, &index, socklen_t(MemoryLayout.size(ofValue: index))) == 0 ? 0 : errno
    #endif
  }

  /// For curl's `CURLOPT_INTERFACE` on a Mac. Android doesn't let apps bind that way: there, curl goes through the relay.
  public var curlInterface: String { "if!\(interface.name)" }
}
