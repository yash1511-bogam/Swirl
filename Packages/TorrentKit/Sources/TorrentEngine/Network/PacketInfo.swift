#if os(Android)
import Android
#elseif os(Linux)
import CLinux
import Glibc
#else
import Darwin
#endif
import Foundation

/// Which of this device's IPv6 addresses a datagram was sent to (IPV6_PKTINFO, RFC 3542), so that the answer leaves from
/// the same one. A device often has several, such as a temporary one and a lasting one, and the system would pick one of
/// its own for every answer, which a node that asked at another one, or a firewall in between, may not take for an answer.
struct PacketInfo: Sendable, Hashable {
  /// The address's 16 bytes as two numbers in the machine's own order, which is only ever copied back as it is.
  var high: UInt64
  var low: UInt64
  /// The interface it arrived on, which an address that only counts on one network needs.
  var interface: UInt32

  // The options' numbers, which the system's headers don't all show to Swift (Darwin's need __APPLE_USE_RFC_3542).
  // They're the kernels' own and don't change: Darwin's, and Linux's, which Android has too.
  #if canImport(Darwin)
  static let receiveOption: Int32 = 61  // IPV6_RECVPKTINFO
  static let option: Int32 = 46  // IPV6_PKTINFO
  /// What control messages are rounded up to (`CMSG_ALIGN`).
  private static let alignment = 4
  #else
  static let receiveOption: Int32 = 49  // IPV6_RECVPKTINFO
  static let option: Int32 = 50  // IPV6_PKTINFO
  private static let alignment = MemoryLayout<Int>.size
  #endif
  /// `struct in6_pktinfo`: the address, then the interface's number.
  private static let size = 20

  private static func aligned(_ length: Int) -> Int { (length + alignment - 1) & ~(alignment - 1) }
  /// Where a control message's data starts (`CMSG_DATA`).
  private static var header: Int { aligned(MemoryLayout<cmsghdr>.size) }
  /// Room for what comes with one datagram: this, and a little for anything else the system adds.
  static var receiveSpace: Int { header + aligned(size) + 64 }

  init(high: UInt64, low: UInt64, interface: UInt32) {
    self.high = high
    self.low = low
    self.interface = interface
  }

  /// From an address written as text, such as "2001:db8::1". Nil if it isn't one.
  init?(address: String, interface: UInt32 = 0) {
    var raw = in6_addr()
    guard inet_pton(AF_INET6, address, &raw) == 1 else { return nil }
    let (high, low) = withUnsafeBytes(of: raw) { ($0.loadUnaligned(fromByteOffset: 0, as: UInt64.self), $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self)) }
    self.init(high: high, low: low, interface: interface)
  }

  /// Reads it from what came with a datagram. Nil if it isn't there, or what's there isn't what it should be.
  init?(control: UnsafeRawBufferPointer) {
    let smallest = MemoryLayout<cmsghdr>.size
    var offset = 0
    while offset + smallest <= control.count {
      let message = control.loadUnaligned(fromByteOffset: offset, as: cmsghdr.self)
      // Linux's length has 64 bits, so that one from anywhere but the system could be more than an `Int` holds.
      let length = Int(clamping: message.cmsg_len)
      // A length that doesn't fit ends what can be read.
      guard length >= smallest, length <= control.count - offset else { return nil }
      if message.cmsg_level == Int32(IPPROTO_IPV6), message.cmsg_type == Self.option, length >= Self.header + Self.size {
        let data = offset + Self.header
        self.init(
          high: control.loadUnaligned(fromByteOffset: data, as: UInt64.self), low: control.loadUnaligned(fromByteOffset: data + 8, as: UInt64.self),
          interface: control.loadUnaligned(fromByteOffset: data + 16, as: UInt32.self))
        return
      }
      offset += Self.aligned(length)
    }
    return nil
  }

  /// The address's bytes, as the system has them.
  private var raw: in6_addr {
    var raw = in6_addr()
    withUnsafeMutableBytes(of: &raw) {
      $0.storeBytes(of: high, toByteOffset: 0, as: UInt64.self)
      $0.storeBytes(of: low, toByteOffset: 8, as: UInt64.self)
    }
    return raw
  }

  /// The address as text.
  var address: String {
    var bytes = raw
    var text = [CChar](repeating: 0, count: 64)
    guard inet_ntop(AF_INET6, &bytes, &text, socklen_t(text.count)) != nil else { return "" }
    return text.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
  }

  /// Whether answers can leave from it: not from a group's address, and not from none.
  var isUnicast: Bool {
    let first = withUnsafeBytes(of: raw) { $0[0] }
    return first != 0xFF && (high != 0 || low != 0)
  }

  /// What sends a datagram from this address (`CMSG_SPACE`, with one message of `CMSG_LEN`).
  func control() -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: Self.header + Self.aligned(Self.size))
    bytes.withUnsafeMutableBytes { raw in
      var message = cmsghdr()
      message.cmsg_len = numericCast(Self.header + Self.size)
      message.cmsg_level = Int32(IPPROTO_IPV6)
      message.cmsg_type = Self.option
      raw.storeBytes(of: message, toByteOffset: 0, as: cmsghdr.self)
      raw.storeBytes(of: high, toByteOffset: Self.header, as: UInt64.self)
      raw.storeBytes(of: low, toByteOffset: Self.header + 8, as: UInt64.self)
      raw.storeBytes(of: interface, toByteOffset: Self.header + 16, as: UInt32.self)
    }
    return bytes
  }

  /// Like `recvfrom`, and also reads which address the datagram was sent to, on a socket that was asked to say.
  static func receive(_ fd: Int32, into buffer: inout [UInt8], from sender: inout sockaddr_storage, control: inout [UInt8]) -> (count: Int, info: PacketInfo?) {
    let room = control.count
    return buffer.withUnsafeMutableBytes { data -> (count: Int, info: PacketInfo?) in
      control.withUnsafeMutableBytes { controlBytes -> (count: Int, info: PacketInfo?) in
        withUnsafeMutablePointer(to: &sender) { senderPointer -> (count: Int, info: PacketInfo?) in
          var vector = iovec(iov_base: data.baseAddress, iov_len: numericCast(data.count))
          return withUnsafeMutablePointer(to: &vector) { vectorPointer -> (count: Int, info: PacketInfo?) in
            var message = msghdr()
            message.msg_name = UnsafeMutableRawPointer(senderPointer)
            message.msg_namelen = socklen_t(MemoryLayout<sockaddr_storage>.size)
            message.msg_iov = vectorPointer
            message.msg_iovlen = numericCast(1)
            message.msg_control = controlBytes.baseAddress
            message.msg_controllen = numericCast(room)
            let count = recvmsg(fd, &message, 0)
            guard count > 0 else { return (count, nil) }
            let used = min(max(Int(clamping: message.msg_controllen), 0), room)
            return (count, PacketInfo(control: UnsafeRawBufferPointer(rebasing: controlBytes[0..<used])))
          }
        }
      }
    }
  }

  /// Like `sendto`, from this address.
  /// - Returns: The system's error, or 0.
  func send(_ fd: Int32, _ data: UnsafeRawBufferPointer, to address: sockaddr_storage, length: socklen_t) -> Int32 {
    var ancillary = self.control()
    let room = ancillary.count
    var name = address
    var vector = iovec(iov_base: UnsafeMutableRawPointer(mutating: data.baseAddress), iov_len: numericCast(data.count))
    return ancillary.withUnsafeMutableBytes { controlBytes -> Int32 in
      withUnsafeMutablePointer(to: &name) { namePointer -> Int32 in
        withUnsafeMutablePointer(to: &vector) { vectorPointer -> Int32 in
          var message = msghdr()
          message.msg_name = UnsafeMutableRawPointer(namePointer)
          message.msg_namelen = length
          message.msg_iov = vectorPointer
          message.msg_iovlen = numericCast(1)
          message.msg_control = controlBytes.baseAddress
          message.msg_controllen = numericCast(room)
          return sendmsg(fd, &message, 0) < 0 ? errno : 0
        }
      }
    }
  }
}

/// Which of this device's addresses each sender last wrote to, so that answers to it leave from there: two generations of
/// at most `most` senders each, so that it stays small however many write.
struct PacketArrivals: Sendable {
  static let most = 1024
  private var current: [PeerAddress: PacketInfo] = [:]
  private var previous: [PeerAddress: PacketInfo] = [:]

  mutating func note(_ info: PacketInfo, from sender: PeerAddress) {
    if current[sender] == nil, current.count >= Self.most {
      previous = current
      current = [:]
    }
    current[sender] = info
  }

  func info(for sender: PeerAddress) -> PacketInfo? { current[sender] ?? previous[sender] }

  mutating func forget(_ sender: PeerAddress) {
    current[sender] = nil
    previous[sender] = nil
  }
}
