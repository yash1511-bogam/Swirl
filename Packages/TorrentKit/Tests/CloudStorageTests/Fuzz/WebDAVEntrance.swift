import Foundation
@testable import CloudStorage

extension CloudFuzz {
  /// What Nextcloud and a NAS answer, for the attack tests to change.
  static var davSeeds: [Data] {
    [
      """
      <?xml version="1.0"?>
      <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:s="http://sabredav.org/ns"><d:response>\
      <d:href>/remote.php/dav/files/alice/films/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype>\
      <d:getlastmodified>Sun, 06 Nov 1994 08:49:37 GMT</d:getlastmodified><d:quota-used-bytes>12</d:quota-used-bytes></d:prop>\
      <d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response><d:response><d:href>/remote.php/dav/files/alice/films/Sintel%20%26%20co.mp4</d:href>\
      <d:propstat><d:prop><d:resourcetype/><d:getcontentlength>129241752</d:getcontentlength><oc:fileid>42</oc:fileid></d:prop>\
      <d:status>HTTP/1.1 200 OK</d:status></d:propstat><d:propstat><d:prop><oc:size/></d:prop><d:status>HTTP/1.1 404 Not Found</d:status>\
      </d:propstat></d:response></d:multistatus>
      """,
      """
      <D:multistatus xmlns:D="DAV:"><D:response><D:href>https://nas.local:5006/films/a.bin</D:href><D:propstat><D:prop>\
      <D:getcontentlength>1</D:getcontentlength><D:resourcetype/></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>\
      <D:response><D:href>/films/b%2F..%2Fc</D:href><D:status>HTTP/1.1 403 Forbidden</D:status></D:response></D:multistatus>
      """,
      """
      <d:multistatus xmlns:d="DAV:"><d:response><d:href>/remote.php/dav/</d:href><d:propstat><d:prop><d:current-user-principal>\
      <d:href>/remote.php/dav/principals/users/alice/</d:href></d:current-user-principal></d:prop><d:status>HTTP/1.1 200 OK</d:status>\
      </d:propstat></d:response></d:multistatus>
      """,
      """
      <?xml version="1.0" encoding="utf-8"?><d:error xmlns:d="DAV:" xmlns:s="http://sabredav.org/ns">\
      <s:exception>Sabre\\DAV\\Exception\\BadRequest</s:exception><s:message>Chunks on server do not sum up</s:message></d:error>
      """,
    ].map { Data($0.utf8) }
  }

  /// Whatever a WebDAV server answers, a listing only holds what's right inside the folder, with names a folder can have, and
  /// what its errors say is short and printable.
  static func davAnswer(_ data: Data) throws {
    if let responses = DAVXML.multistatus(data), let folder = URL(string: "https://nas.local:5006/films/") {
      try check(WebDAVDrive.items(responses, in: "films", at: folder), in: "films")
      for response in responses { _ = WebDAVDrive.item(response, path: "films/x") }
    }
    if let message = DAVXML.text(of: DAVName(namespace: DAVName.sabre, name: "message"), in: data) {
      let shown = WebDAVDrive.shown(message)
      guard shown.unicodeScalars.count <= 300, !shown.unicodeScalars.contains(where: { $0.value < 32 }) else {
        throw Violation("an error was shown as \"\(shown)\"")
      }
    }
  }
}
