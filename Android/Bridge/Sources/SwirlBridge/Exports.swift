#if os(Android)
import Android
#elseif os(Linux)
import Glibc
#endif
import CloudStorage
import Foundation
import MediaKit
#if os(Android)
import SwirlJNI
#endif
import TorrentEngine

// What the JNI side calls. See Sources/SwirlJNI. Other systems host the engine with `EngineHost` (Host.swift) instead.

#if os(Android)
@_cdecl("swirl_start")
public func swirlStart(_ options: UnsafePointer<UInt8>, _ count: Int) {
  guard let options = try? JSONDecoder().decode(Engine.Options.self, from: Data(bytes: options, count: count)) else { return }
  Engine.prepare(options)
  DeviceKeys.wrapper = KeystoreWrapper()
  let isStarted = DispatchSemaphore(value: 0)
  Task { @MainActor in
    Engine.start(options)
    isStarted.signal()
  }
  isStarted.wait()
}

@_cdecl("swirl_call")
public func swirlCall(
  _ method: UnsafePointer<CChar>, _ arguments: UnsafePointer<UInt8>, _ count: Int, _ length: UnsafeMutablePointer<Int>
) -> UnsafeMutablePointer<UInt8> {
  let name = String(cString: method), given = Data(bytes: arguments, count: count)
  let answer = Locked(Data()), isAnswered = DispatchSemaphore(value: 0)
  Task { @MainActor in
    let data = await Engine.answer(name, given)
    answer.withLock { $0 = data }
    isAnswered.signal()
  }
  isAnswered.wait()
  let data = answer.withLock { $0 }
  let bytes = UnsafeMutablePointer<UInt8>.allocate(capacity: max(data.count, 1))
  data.copyBytes(to: bytes, count: data.count)
  length.pointee = data.count
  return bytes
}

@_cdecl("swirl_stop")
public func swirlStop() {
  let isStopped = DispatchSemaphore(value: 0)
  Task { @MainActor in
    await Engine.stop()
    isStopped.signal()
  }
  _ = isStopped.wait(timeout: .now() + 12)
}
#endif

/// What a call that failed answers, on every system.
func problem(_ error: any Error) -> JSON.Object {
  // The case's own name, without what it carries: "serverChanged".
  let code = String(describing: error).prefix { $0.isLetter || $0.isNumber }
  let message = (error as? MediaError)?.message ?? error.localizedDescription
  var result: JSON.Object = ["message": message, "code": String(code)]
  // What to say yes to: the fingerprint of a server's key that's new, changed, or not the one typed.
  if let fingerprint = (error as? CloudError)?.serverFingerprint { result["detail"] = fingerprint }
  return result
}

#if os(Android)
private struct KeystoreWrapper: KeyWrapper {
  func wrap(_ key: Data) throws -> Data { try protect(key, unwrapping: false) }
  func unwrap(_ key: Data) throws -> Data { try protect(key, unwrapping: true) }

  private func protect(_ key: Data, unwrapping: Bool) throws -> Data {
    var count = 0
    let result = key.withUnsafeBytes { swirl_protect(unwrapping ? 1 : 0, $0.bindMemory(to: UInt8.self).baseAddress!, $0.count, &count) }
    guard let result else { throw CloudError.vaultUnavailable }
    defer { free(result) }
    return Data(bytes: result, count: count)
  }
}
#endif
