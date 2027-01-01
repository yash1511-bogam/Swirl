import Foundation
import Testing

@testable import DownloadKit

/// The one place that says what a link is, from what its server answers, and from the address alone when it can't be asked.
@Suite("What links are")
struct LinkInspectorTests {
  private static let metalink = """
    <metalink xmlns="urn:ietf:params:xml:ns:metalink"><file name="a.iso"><size>10</size><url>a.iso</url></file></metalink>
    """

  private func serve(_ server: TestServer) {
    server.route("files.example") { request in
      switch request.path {
      case "/file.zip": TestServer.file(request, size: 1 << 20, headers: ["Content-Type": "application/zip"])
      case "/page": TestServer.Response(headers: ["Content-Type": "text/html; charset=utf-8"], body: .data(Data("<!doctype html><title>Hi</title>".utf8)))
      case "/linux.torrent":
        TestServer.Response(headers: ["Content-Type": "application/x-bittorrent"], body: .data(Data("d8:announce4:x.yz4:infod4:name1:xee".utf8)))
      case "/get?id=1": TestServer.Response(headers: ["Content-Type": "application/octet-stream"], body: .data(Data("d4:infod6:lengthi1eee".utf8)))
      case "/list.meta4": TestServer.Response(headers: ["Content-Type": "application/metalink4+xml"], body: .data(Data(Self.metalink.utf8)))
      case "/movie.mp4": TestServer.file(request, size: 1_000, headers: ["Content-Type": "video/mp4"])
      case "/report":
        TestServer.Response(
          headers: ["Content-Disposition": "attachment; filename=\"Report 2024.pdf\"", "Content-Type": "application/pdf"], body: .data(Data("%PDF-1.7".utf8)))
      case "/go": TestServer.Response(status: 302, headers: ["Location": "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"])
      default: TestServer.Response(status: 404)
      }
    }
    server.route("www.youtube.com") { _ in TestServer.Response(headers: ["Content-Type": "text/html"], body: .data(Data("<html></html>".utf8))) }
  }

  @Test func whatTheServerSays() async throws {
    let server = try await TestServer.start()
    defer { server.stop() }
    serve(server)
    let inspector = LinkInspector(network: server.network())
    func inspect(_ link: String) async throws -> LinkFacts {
      let url = try #require(URL(string: link))
      return await inspector.inspect(url)
    }

    let file = try await inspect("http://files.example/file.zip")
    #expect(file.kind == .file)
    #expect(file.name == "file.zip")
    #expect(file.size == 1 << 20)
    #expect(file.type == "application/zip")
    #expect(file.canContinue == true)
    #expect(file.isConfirmed)
    // Only the start was asked for.
    #expect(server.requests(to: "files.example").first?["range"] == "bytes=0-4095")

    let page = try await inspect("http://files.example/page")
    #expect(page.kind == .page)
    #expect(page.alternatives == [.videoPage, .file])
    #expect(page.name == nil)
    #expect(try await inspect("http://files.example/linux.torrent").kind == .torrent)
    // What it is, even where the server doesn't say.
    let sniffed = try await inspect("http://files.example/get?id=1")
    #expect(sniffed.kind == .torrent)
    #expect(sniffed.alternatives == [.file])
    #expect(try await inspect("http://files.example/list.meta4").kind == .metalink)
    let movie = try await inspect("http://files.example/movie.mp4")
    #expect(movie.kind == .file)
    #expect(movie.alternatives == [.videoPage])
    let report = try await inspect("http://files.example/report")
    #expect(report.kind == .file)
    #expect(report.name == "Report 2024.pdf")
    let video = try await inspect("http://www.youtube.com/watch?v=abc")
    #expect(video.kind == .videoPage)
    #expect(video.alternatives == [.page, .file])
    let magnet = try await inspect("http://files.example/go")
    #expect(magnet.kind == .magnet)
    #expect(magnet.url.scheme == "magnet")
  }

  @Test func guessesWhenTheServerCantBeAsked() async throws {
    let server = try await TestServer.start()
    defer { server.stop() }
    serve(server)
    let inspector = LinkInspector(network: server.network())
    func inspect(_ link: String) async throws -> LinkFacts {
      let url = try #require(URL(string: link))
      return await inspector.inspect(url)
    }

    let missing = try await inspect("http://files.example/missing.iso")
    #expect(missing.kind == .file)
    #expect(!missing.isConfirmed)
    #expect(missing.problem == .notFound)
    #expect(missing.name == "missing.iso")
    #expect(missing.alternatives == [.torrent, .metalink, .videoPage, .page])
    // An address of this device, which the person didn't type, isn't asked at all.
    let local = try await inspect("http://127.0.0.1/x.zip")
    #expect(local.problem == .localAddress(host: "127.0.0.1"))
    #expect(!local.isConfirmed)
    #expect(server.requests(to: "127.0.0.1").isEmpty)
    let link = try await inspect("magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=x")
    #expect(link.kind == .magnet)
    #expect(link.isConfirmed)
    let ftp = try await inspect("ftp://files.example/pub/x.iso")
    #expect(ftp.kind == .file)
    #expect(ftp.problem == .unsupported(scheme: "ftp"))
    #expect(ftp.name == "x.iso")
  }

  @Test func whatTheAppKnowsAboutVideosComesFirst() async throws {
    let server = try await TestServer.start()
    defer { server.stop() }
    serve(server)
    let inspector = LinkInspector(network: server.network(), recognizesVideo: { $0.path() == "/page" })
    let url = try #require(URL(string: "http://files.example/page"))
    let page = await inspector.inspect(url)
    #expect(page.kind == .videoPage)
    #expect(page.alternatives == [.page, .file])
  }

  @Test func whatsBehindPagesAndMetalinkLinks() async throws {
    let server = try await TestServer.start()
    defer { server.stop() }
    serve(server)
    server.route("site.example") { request in
      switch request.path {
      case "/start": TestServer.Response(status: 301, headers: ["Location": "http://site.example/files/"])
      case "/files/": TestServer.Response(headers: ["Content-Type": "text/html"], body: .data(Data("<a href=a.zip>A</a> <a href=../b.iso>B</a>".utf8)))
      default: TestServer.Response(status: 404)
      }
    }
    let inspector = LinkInspector(network: server.network())
    // Links are read from where the page ended up.
    let page = try await inspector.pageLinks(try #require(URL(string: "http://site.example/start")))
    #expect(page.links.map(\.url.absoluteString) == ["http://site.example/files/a.zip", "http://site.example/b.iso"])
    await #expect(throws: DownloadError.self) { try await inspector.pageLinks(try #require(URL(string: "http://files.example/file.zip"))) }
    let metalink = try await inspector.metalink(try #require(URL(string: "http://files.example/list.meta4")))
    #expect(metalink.files.first?.mirrors.first?.url.absoluteString == "http://files.example/a.iso")
    await #expect(throws: DownloadError.self) { try await inspector.metalink(try #require(URL(string: "http://files.example/missing.meta4"))) }
  }
}
