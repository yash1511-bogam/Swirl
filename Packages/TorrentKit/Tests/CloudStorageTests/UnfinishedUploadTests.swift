import Foundation
import Synchronization
import Testing
@testable import CloudStorage

/// Uploads that were begun and never finished keep their parts at the service, which can cost money. Swirl finds its own
/// and those the service lists, tells them apart, and removes them.
@Suite("Unfinished uploads", .serialized, .timeLimit(.minutes(5)))
struct UnfinishedUploadTests {
  enum Kind: Sendable { case s3, azure }

  private static let s3 = StreamingS3()
  private static let azure = StreamingAzure()
  private static let hostile = HostileS3()
  private static let ready: Void = {
    SimulatedServices.add(s3, at: "s3.tidy.test")
    SimulatedServices.add(azure, at: "azure.tidy.test")
    SimulatedServices.add(hostile, at: "s3.hostile.test")
  }()

  private static let keys: [CloudField: String] = [.keyID: "key", .secretKey: "good"]

  private static func drive(_ kind: Kind) -> any CloudDrive {
    _ = ready
    switch kind {
    case .s3:
      return S3Drive(CloudAccount(provider: .s3, name: "", values: keys), bucket: "films", endpoint: EndpointFinder(host: "s3.tidy.test", region: "auto"), partSize: 5 << 20)
    case .azure:
      return AzureDrive(
        CloudAccount(provider: .azure, name: "", values: [.accountName: "films", .secretKey: StreamingAzure.key, .bucket: "container"]), endpoint: "https://azure.tidy.test",
        partSize: 5 << 20)
    }
  }

  private static func refuse(_ kind: Kind, _ isOn: Bool) {
    switch kind {
    case .s3: s3.refuse(isOn)
    case .azure: azure.refuse(isOn)
    }
  }

  /// Sends all of a file to a service that then refuses to put it together, as if the app had quit right before.
  private static func leave(_ kind: Kind, _ drive: any CloudDrive, _ path: String, size: Int) async throws {
    refuse(kind, true)
    defer { refuse(kind, false) }
    let writer = try await drive.write(to: path, size: Int64(size), resuming: nil) { _ in }
    for start in stride(from: 0, to: size, by: 1 << 20) { try await writer.write(Data(count: min(1 << 20, size - start))) }
    await #expect(throws: CloudError.accessDenied) { try await writer.finish() }
  }

  @Test func s3ListsItsOwnAndOthersAndRemovesThem() async throws {
    let drive = Self.drive(.s3)
    try await Self.leave(.s3, drive, "left.bin", size: 12 << 20)
    _ = Self.s3.begin("Backups/other.tar")
    #expect(drive.rememberedUploads.map(\.path) == ["left.bin"])
    let found = try await drive.unfinishedUploads()
    #expect(found.isComplete && found.uploads.count == 2)
    let mine = try #require(found.uploads.first { $0.path == "left.bin" })
    let theirs = try #require(found.uploads.first { $0.path == "Backups/other.tar" })
    #expect(mine.isSwirls && mine.stored == 12 << 20 && mine.started != nil)
    #expect(!theirs.isSwirls && theirs.stored == 0)
    try await drive.remove(mine)
    try await drive.remove(theirs)
    #expect(Self.s3.unfinished.isEmpty)
    #expect(try await drive.unfinishedUploads().uploads.isEmpty && drive.rememberedUploads.isEmpty)
    // One that's gone already is no problem.
    try await drive.remove(mine)
  }

  @Test func azureFindsBlocksThatWereNeverPutTogether() async throws {
    let drive = Self.drive(.azure)
    try await Self.leave(.azure, drive, "left.bin", size: 12 << 20)
    Self.azure.leave("other.bin", blocks: 2)
    let found = try await drive.unfinishedUploads()
    let mine = try #require(found.uploads.first { $0.path == "left.bin" })
    let theirs = try #require(found.uploads.first { $0.path == "other.bin" })
    #expect(mine.isSwirls && mine.stored == 12 << 20)
    #expect(!theirs.isSwirls && theirs.stored == 2_000)
    try await drive.remove(mine)
    #expect(Self.azure.uncommitted("left.bin") == 0 && Self.azure.file("left.bin") == nil)
    try await drive.remove(theirs)
    #expect(Self.azure.uncommitted("other.bin") == 0 && Self.azure.file("other.bin") == nil)
    #expect(try await drive.unfinishedUploads().uploads.isEmpty)
  }

  /// Blocks of another upload of the same name would go too, so Swirl's own aren't removed then.
  @Test func azureKeepsAnotherUploadsBlocks() async throws {
    let drive = try #require(Self.drive(.azure) as? AzureDrive)
    try await Self.leave(.azure, drive, "shared.bin", size: 6 << 20)
    let note = try #require(UploadLedger.shared.entries(of: drive.owner).first)
    Self.azure.leave("shared.bin", blocks: 1)
    await #expect(throws: CloudError.busy) { try await drive.remove(UnfinishedUpload(note: note)) }
    #expect(Self.azure.uncommitted("shared.bin") == 3)
    // Asked for by its name, as the list shows it then, it goes with all of them.
    let found = try await drive.unfinishedUploads()
    let all = try #require(found.uploads.first { $0.path == "shared.bin" })
    try await drive.remove(all)
    #expect(Self.azure.uncommitted("shared.bin") == 0)
  }

  @Test func uploadsOnTheirWayArentListed() async throws {
    let drive = Self.drive(.s3)
    let writer = try await drive.write(to: "busy.bin", size: 12 << 20, resuming: nil) { _ in }
    try await writer.write(Data(count: 6 << 20))
    #expect(drive.rememberedUploads.isEmpty)
    #expect(try await !drive.unfinishedUploads().uploads.contains { $0.path == "busy.bin" })
    await writer.cancel()
    #expect(Self.s3.unfinished.isEmpty)
  }

  /// SFTP and FTP keep nothing of the kind: their unfinished files are in the folder, ending in ".part".
  @Test func serversKeepNoneOfTheirOwn() async throws {
    let drive = SFTPDrive(CloudAccount(provider: .sftp, name: ""))
    #expect(!drive.keepsUnfinishedUploads && drive.rememberedUploads.isEmpty)
    #expect(try await drive.unfinishedUploads().uploads.isEmpty)
    #expect(Self.drive(.s3).keepsUnfinishedUploads && Self.drive(.azure).keepsUnfinishedUploads)
  }

  @Test func damagedListsAreReadCarefully() async throws {
    _ = Self.ready
    let drive = S3Drive(CloudAccount(provider: .s3, name: "", values: Self.keys), bucket: "films", endpoint: EndpointFinder(host: "s3.hostile.test", region: "auto"))
    Self.hostile.mode(.garbage)
    await #expect(throws: CloudError.busy) { try await drive.unfinishedUploads() }
    // Far too many, some of them unusable: only the most it lists, none of those, and parts of impossible sizes don't count.
    Self.hostile.mode(.crowd)
    let crowd = try await drive.unfinishedUploads()
    #expect(crowd.uploads.count == UnfinishedUpload.most)
    #expect(crowd.uploads.allSatisfy { UnfinishedUpload.isUsable($0.path) && !$0.path.isEmpty })
    #expect(crowd.uploads.filter { $0.stored != nil }.count == UnfinishedUpload.sized && crowd.uploads.allSatisfy { $0.stored == nil || $0.stored == 12 })
    // A list that says there's more, but always points at the same place, ends.
    Self.hostile.mode(.loop)
    let loop = try await drive.unfinishedUploads()
    #expect(!loop.isComplete && loop.uploads.count == 1)
  }
}

/// An S3 service whose lists of unfinished uploads are damaged or made to cause trouble.
final class HostileS3: SimulatedServices.Service {
  enum Mode: Sendable { case garbage, crowd, loop }
  private let current = Mutex(Mode.garbage)

  func mode(_ mode: Mode) { current.withLock { $0 = mode } }

  func answer(_ call: SimulatedServices.Call) -> SimulatedServices.Answer {
    let query = call.query
    func xml(_ text: String) -> SimulatedServices.Answer { SimulatedServices.Answer(body: Data(text.utf8)) }
    if query["uploadId"] != nil {
      return xml("<ListPartsResult><Part><Size>-5</Size></Part><Part><Size>99999999999999</Size></Part><Part><Size>abc</Size></Part><Part><Size>12</Size></Part><IsTruncated>false</IsTruncated></ListPartsResult>")
    }
    switch current.withLock({ $0 }) {
    case .garbage: return xml("<<< this isn't a list")
    case .crowd:
      var rows = (0..<1_500).map { "<Upload><Key>file \($0).bin</Key><UploadId>id-\($0)</UploadId></Upload>" }
      rows.insert("<Upload><Key></Key><UploadId>empty</UploadId></Upload>", at: 0)
      rows.insert("<Upload><Key>tab\there</Key><UploadId>tab</UploadId></Upload>", at: 1)
      rows.insert("<Upload><Key>\(String(repeating: "a", count: 3_000))</Key><UploadId>long</UploadId></Upload>", at: 2)
      rows.insert("<Upload><Key>twice.bin</Key><UploadId>id-7</UploadId></Upload>", at: 3)
      return xml("<ListMultipartUploadsResult>\(rows.joined())<IsTruncated>false</IsTruncated></ListMultipartUploadsResult>")
    case .loop:
      return xml(
        "<ListMultipartUploadsResult><Upload><Key>again.bin</Key><UploadId>again</UploadId></Upload><IsTruncated>true</IsTruncated><NextKeyMarker>same</NextKeyMarker><NextUploadIdMarker>same</NextUploadIdMarker></ListMultipartUploadsResult>")
    }
  }
}
