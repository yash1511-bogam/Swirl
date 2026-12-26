import Foundation
import TorrentEngine
import UniformTypeIdentifiers

/// A node in a torrent's folder hierarchy.
struct FileNode: Identifiable, Hashable {
  var id: String
  var name: String
  var children: [FileNode]?
  var indices: [Int]
  var length: Int64
  var completed: Int64
  var file: FileSnapshot?

  var progress: Double { length == 0 ? 1 : Double(completed) / Double(length) }

  static func tree(from files: [FileSnapshot]) -> [FileNode] {
    final class Builder {
      var name: String
      var path: String
      var folders: [String: Builder] = [:]
      var order: [String] = []
      var files: [FileSnapshot] = []
      init(name: String, path: String) {
        self.name = name
        self.path = path
      }
    }
    let root = Builder(name: "", path: "")
    for file in files {
      var node = root
      for component in file.path.dropLast() {
        if node.folders[component] == nil {
          node.folders[component] = Builder(name: component, path: node.path + "/" + component)
          node.order.append(component)
        }
        node = node.folders[component]!
      }
      node.files.append(file)
    }
    func build(_ builder: Builder) -> [FileNode] {
      var nodes: [FileNode] = builder.order.map { key in
        let folder = builder.folders[key]!
        let children = build(folder)
        return FileNode(
          id: folder.path, name: folder.name, children: children, indices: children.flatMap(\.indices),
          length: children.reduce(0) { $0 + $1.length }, completed: children.reduce(0) { $0 + $1.completed }, file: nil)
      }
      nodes += builder.files.map { file in
        FileNode(
          id: "#\(file.index)", name: file.name, children: nil, indices: [file.index], length: file.length,
          completed: Int64(Double(file.length) * file.progress), file: file)
      }
      return nodes.sorted { a, b in
        if (a.children == nil) != (b.children == nil) { return a.children != nil }
        return a.name.localizedStandardCompare(b.name) == .orderedAscending
      }
    }
    return build(root)
  }
}

extension FileSnapshot {
  var type: UTType? { UTType(filenameExtension: (name as NSString).pathExtension) }
  var isPlayable: Bool { type?.conforms(to: .audiovisualContent) ?? false }
  var symbol: String { type?.symbol ?? "document" }
}

extension UTType {
  static let torrent = UTType(importedAs: "org.bittorrent.torrent", conformingTo: .data)

  var symbol: String {
    if conforms(to: .movie) { return "film" }
    if conforms(to: .audio) { return "music.note" }
    if conforms(to: .image) { return "photo" }
    if conforms(to: .archive) || conforms(to: .diskImage) { return "shippingbox" }
    if conforms(to: .text) { return "text.document" }
    return "document"
  }
}
