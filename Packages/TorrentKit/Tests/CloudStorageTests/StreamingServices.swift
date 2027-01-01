import CryptoKit
import Foundation
import Synchronization
@testable import CloudStorage

/// Services for files far larger than a test could keep: each keeps only what it states about a file, and the SHA-256 of
/// its bytes in their order, worked out as the parts arrive. They don't check signatures, which `SimulatedServices` does.
/// Each also answers what unfinished uploads it keeps, and removes them.

/// The bytes of a file in their order, from parts that arrive in any order, by their number. Those that come early wait
/// until the gap before them closes, so at most as many as go at once are kept.
final class InOrder: Sendable {
  private struct State {
    var next: Int64 = 0
    var waiting: [Int64: Data] = [:]
    var hash = SHA256()
    var size: Int64 = 0
  }
  private let state = Mutex(State())

  func add(_ data: Data, at place: Int64) {
    state.withLock { state in
      // Sent again after its answer got lost, once it was counted already.
      guard place >= state.next else { return }
      state.waiting[place] = data
      while let next = state.waiting.removeValue(forKey: state.next) {
        state.hash.update(data: next)
        state.size += Int64(next.count)
        state.next += 1
      }
    }
  }

  /// Nil while parts are missing.
  var digest: (size: Int64, sha256: Data)? {
    state.withLock { state in
      guard state.waiting.isEmpty else { return nil }
      return (state.size, Data(state.hash.finalize()))
    }
  }
}

/// A file a service keeps, as far as a test needs to know it.
struct KeptFile: Sendable {
  var size: Int64
  var sha256: Data
}

private func xml(_ text: String, _ status: Int = 200, _ headers: [String: String] = [:]) -> SimulatedServices.Answer {
  SimulatedServices.Answer(status: status, body: Data(text.utf8), headers: headers)
}

final class StreamingS3: SimulatedServices.Service {
  private struct Part {
    var md5: Data
    var sha256: Data
    var size: Int64
  }
  private struct Upload {
    var key: String
    var parts: [Int: Part] = [:]
    var bytes = InOrder()
  }
  private struct State {
    var uploads: [String: Upload] = [:]
    var files: [String: (kept: KeptFile, tag: String, composite: String)] = [:]
    var count = 0
    var busyParts = 0
    var refusesCompleting = false
  }
  private let state = Mutex(State())

  /// Refuses to put uploads together from now on, or not.
  func refuse(_ isOn: Bool) { state.withLock { $0.refusesCompleting = isOn } }
  /// The next this many parts are answered "slow down".
  func busy(_ parts: Int) { state.withLock { $0.busyParts = parts } }
  func file(_ key: String) -> KeptFile? { state.withLock { $0.files[key]?.kept } }
  var unfinished: [String] { state.withLock { Array($0.uploads.keys) } }

  /// An upload that another app began and left.
  func begin(_ key: String) -> String {
    state.withLock { state in
      state.count += 1
      state.uploads["other-\(state.count)"] = Upload(key: key)
      return "other-\(state.count)"
    }
  }

  func answer(_ call: SimulatedServices.Call) -> SimulatedServices.Answer {
    let parts = call.path.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
    let key = parts.count > 1 ? String(parts[1]) : "", query = call.query
    return state.withLock { state in
      switch call.method {
      case "GET" where key.isEmpty && query["uploads"] != nil:
        let rows = state.uploads.filter { $0.value.key.hasPrefix(query["prefix"] ?? "") }.sorted { $0.key < $1.key }.map {
          "<Upload><Key>\($0.value.key)</Key><UploadId>\($0.key)</UploadId><Initiated>2026-01-02T03:04:05.000Z</Initiated></Upload>"
        }
        return xml("<ListMultipartUploadsResult>\(rows.joined())<IsTruncated>false</IsTruncated></ListMultipartUploadsResult>")
      case "GET" where key.isEmpty:
        let rows = state.files.keys.sorted().map { "<Contents><Key>\($0)</Key><Size>\(state.files[$0]!.kept.size)</Size></Contents>" }
        return xml("<ListBucketResult>\(rows.joined())<IsTruncated>false</IsTruncated></ListBucketResult>")
      case "GET" where query["uploadId"] != nil:
        guard let upload = state.uploads[query["uploadId"]!] else { return xml("<Error><Code>NoSuchUpload</Code></Error>", 404) }
        let rows = upload.parts.keys.sorted().map { "<Part><PartNumber>\($0)</PartNumber><Size>\(upload.parts[$0]!.size)</Size></Part>" }
        return xml("<ListPartsResult>\(rows.joined())<IsTruncated>false</IsTruncated></ListPartsResult>")
      case "POST" where query["uploads"] != nil:
        state.count += 1
        state.uploads["swirl-\(state.count)"] = Upload(key: key)
        return xml("<InitiateMultipartUploadResult><UploadId>swirl-\(state.count)</UploadId></InitiateMultipartUploadResult>")
      case "PUT" where query["uploadId"] != nil:
        guard state.uploads[query["uploadId"]!] != nil, let number = Int(query["partNumber"] ?? "") else { return xml("<Error><Code>NoSuchUpload</Code></Error>", 404) }
        if state.busyParts > 0 {
          state.busyParts -= 1
          return xml("<Error><Code>SlowDown</Code></Error>", 503)
        }
        let part = Part(md5: Data(Insecure.MD5.hash(data: call.body)), sha256: Data(SHA256.hash(data: call.body)), size: Int64(call.body.count))
        state.uploads[query["uploadId"]!]?.parts[number] = part
        state.uploads[query["uploadId"]!]?.bytes.add(call.body, at: Int64(number - 1))
        var headers = ["ETag": "\"\(part.md5.hexString)\""]
        if !call["x-amz-checksum-sha256"].isEmpty { headers["x-amz-checksum-sha256"] = part.sha256.base64EncodedString() }
        return SimulatedServices.Answer(headers: headers)
      case "POST" where query["uploadId"] != nil:
        guard let upload = state.uploads[query["uploadId"]!], let listed = XMLElement.parse(call.body)?.all("Part") else { return xml("<Error><Code>NoSuchUpload</Code></Error>", 404) }
        if state.refusesCompleting { return xml("<Error><Code>AccessDenied</Code><Message>Access Denied</Message></Error>", 403) }
        let numbers = listed.compactMap { $0.text("PartNumber").flatMap(Int.init) }
        guard !numbers.isEmpty, numbers == Array(1...numbers.count), numbers.allSatisfy({ upload.parts[$0] != nil }), let digest = upload.bytes.digest else {
          return xml("<Error><Code>InvalidPart</Code></Error>", 400)
        }
        if call["if-none-match"] == "*", state.files[key] != nil { return xml("<Error><Code>PreconditionFailed</Code></Error>", 412) }
        let used = numbers.map { upload.parts[$0]! }
        let tag = Data(Insecure.MD5.hash(data: used.reduce(into: Data()) { $0 += $1.md5 })).hexString + "-\(used.count)"
        let composite = Data(SHA256.hash(data: used.reduce(into: Data()) { $0 += $1.sha256 })).base64EncodedString() + "-\(used.count)"
        state.files[key] = (KeptFile(size: digest.size, sha256: digest.sha256), tag, composite)
        state.uploads[query["uploadId"]!] = nil
        return xml("<CompleteMultipartUploadResult><ETag>&quot;\(tag)&quot;</ETag><ChecksumSHA256>\(composite)</ChecksumSHA256></CompleteMultipartUploadResult>")
      case "HEAD":
        guard let file = state.files[key] else { return SimulatedServices.Answer(status: 404) }
        var headers = ["Content-Length": "\(file.kept.size)", "ETag": "\"\(file.tag)\""]
        if call["x-amz-checksum-mode"] == "ENABLED" { headers["x-amz-checksum-sha256"] = file.composite }
        return SimulatedServices.Answer(headers: headers)
      case "DELETE" where query["uploadId"] != nil:
        guard state.uploads.removeValue(forKey: query["uploadId"]!) != nil else { return xml("<Error><Code>NoSuchUpload</Code></Error>", 404) }
        return SimulatedServices.Answer(status: 204)
      case "DELETE":
        state.files[key] = nil
        return SimulatedServices.Answer(status: 204)
      default: return xml("<Error><Code>MethodNotAllowed</Code></Error>", 405)
      }
    }
  }
}

final class StreamingAzure: SimulatedServices.Service {
  static let key = Data("a storage account key of 64 bytes".utf8).base64EncodedString()
  private struct Blob {
    var kept: KeptFile
    var md5: String
    var tag: String
  }
  private struct State {
    var blobs: [String: Blob] = [:]
    /// Blocks that were never put together, by blob and block, with their size.
    var blocks: [String: [String: Int64]] = [:]
    var bytes: [String: InOrder] = [:]
    var count = 0
    var refusesCommits = false
  }
  private let state = Mutex(State())

  /// Refuses to put blocks together from now on, or not.
  func refuse(_ isOn: Bool) { state.withLock { $0.refusesCommits = isOn } }
  func file(_ name: String) -> KeptFile? { state.withLock { $0.blobs[name]?.kept } }
  func uncommitted(_ name: String) -> Int { state.withLock { $0.blocks[name]?.count ?? 0 } }

  /// Blocks that another app sent and left, under its own names.
  func leave(_ name: String, blocks: Int) {
    state.withLock { state in
      for index in 0..<blocks { state.blocks[name, default: [:]][Data("other app block \(index)".utf8).base64EncodedString()] = 1_000 }
    }
  }

  /// Swirl names its blocks after its upload, with their number at the end.
  private static func index(of block: String) -> Int64? {
    guard let text = Data(base64Encoded: block).map({ String(decoding: $0, as: UTF8.self) }), let dash = text.lastIndex(of: "-") else { return nil }
    return Int64(text[text.index(after: dash)...])
  }

  func answer(_ call: SimulatedServices.Call) -> SimulatedServices.Answer {
    func problem(_ code: String, _ status: Int) -> SimulatedServices.Answer { SimulatedServices.Answer(status: status, headers: ["x-ms-error-code": code]) }
    let parts = call.path.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
    let name = parts.count > 1 ? String(parts[1]) : "", query = call.query
    return state.withLock { state in
      switch (call.method, query["comp"]) {
      case ("GET", "list"):
        var names = Set(state.blobs.keys)
        if query["include"]?.contains("uncommittedblobs") == true { names.formUnion(state.blocks.filter { !$0.value.isEmpty }.keys) }
        let rows = names.sorted().map { "<Blob><Name>\($0)</Name><Properties><Content-Length>\(state.blobs[$0]?.kept.size ?? 0)</Content-Length></Properties></Blob>" }
        return xml("<EnumerationResults><Blobs>\(rows.joined())</Blobs><NextMarker /></EnumerationResults>")
      case ("GET", "blocklist"):
        let blocks = state.blocks[name] ?? [:]
        guard !blocks.isEmpty || state.blobs[name] != nil else { return problem("BlobNotFound", 404) }
        let rows = blocks.keys.sorted().map { "<Block><Name>\($0)</Name><Size>\(blocks[$0]!)</Size></Block>" }
        return xml("<BlockList><CommittedBlocks /><UncommittedBlocks>\(rows.joined())</UncommittedBlocks></BlockList>")
      case ("PUT", "block"):
        guard let block = query["blockid"] else { return problem("InvalidQueryParameterValue", 400) }
        state.blocks[name, default: [:]][block] = Int64(call.body.count)
        if let index = Self.index(of: block) {
          // Kept in the list first: one that the subscript's default made would be thrown away again at once.
          let bytes = state.bytes[name] ?? InOrder()
          state.bytes[name] = bytes
          bytes.add(call.body, at: index)
        }
        return SimulatedServices.Answer(status: 201, headers: ["Content-MD5": base64MD5(call.body)])
      case ("PUT", "blocklist"):
        if state.refusesCommits, !call.body.isEmpty, XMLElement.parse(call.body)?.all("Latest").isEmpty == false { return problem("AuthorizationFailure", 403) }
        if call["If-None-Match"] == "*", state.blobs[name] != nil { return problem("BlobAlreadyExists", 409) }
        let ids = XMLElement.parse(call.body)?.all("Latest").map(\.text) ?? []
        guard ids.allSatisfy({ state.blocks[name]?[$0] != nil }) else { return problem("InvalidBlockList", 400) }
        let size = ids.reduce(Int64(0)) { $0 + (state.blocks[name]?[$1] ?? 0) }
        let digest: (size: Int64, sha256: Data)?
        if ids.isEmpty { digest = (0, Data(SHA256.hash(data: Data()))) } else { digest = state.bytes[name]?.digest }
        guard let digest, digest.size == size else { return problem("InvalidBlockList", 400) }
        state.count += 1
        state.blobs[name] = Blob(kept: KeptFile(size: size, sha256: digest.sha256), md5: call["x-ms-blob-content-md5"], tag: "\"0x\(state.count)\"")
        // Blocks that weren't put together go.
        state.blocks[name] = nil
        state.bytes[name] = nil
        return SimulatedServices.Answer(status: 201, headers: ["ETag": state.blobs[name]!.tag])
      case ("HEAD", _):
        guard let blob = state.blobs[name] else { return problem("BlobNotFound", 404) }
        var headers = ["Content-Length": "\(blob.kept.size)", "ETag": blob.tag]
        if !blob.md5.isEmpty { headers["Content-MD5"] = blob.md5 }
        return SimulatedServices.Answer(headers: headers)
      case ("DELETE", _): return state.blobs.removeValue(forKey: name) == nil ? problem("BlobNotFound", 404) : SimulatedServices.Answer(status: 202)
      default: return problem("UnsupportedHttpVerb", 405)
      }
    }
  }
}
