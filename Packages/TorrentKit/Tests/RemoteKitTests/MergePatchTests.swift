import Foundation
import Testing
@testable import RemoteKit

/// States travel whole once, and then as JSON Merge Patches (RFC 7396).
@Suite("Merge patches")
struct MergePatchTests {
  private func json(_ text: String) -> JSONValue { try! JSONValue(parsing: Data(text.utf8)) }

  private func id(_ number: Int) -> String {
    let digits = String(number, radix: 16)
    return String(repeating: "0", count: 40 - digits.count) + digits
  }

  /// RFC 7396, appendix A: the target, the patch, and the result.
  @Test func appliesPatches() {
    let cases = [
      (#"{"a":"b"}"#, #"{"a":"c"}"#, #"{"a":"c"}"#), (#"{"a":"b"}"#, #"{"b":"c"}"#, #"{"a":"b","b":"c"}"#), (#"{"a":"b"}"#, #"{"a":null}"#, "{}"),
      (#"{"a":"b","b":"c"}"#, #"{"a":null}"#, #"{"b":"c"}"#), (#"{"a":["b"]}"#, #"{"a":"c"}"#, #"{"a":"c"}"#),
      (#"{"a":"c"}"#, #"{"a":["b"]}"#, #"{"a":["b"]}"#), (#"{"a":{"b":"c"}}"#, #"{"a":{"b":"d","c":null}}"#, #"{"a":{"b":"d"}}"#),
      (#"{"a":[{"b":"c"}]}"#, #"{"a":[1]}"#, #"{"a":[1]}"#), (#"["a","b"]"#, #"["c","d"]"#, #"["c","d"]"#), (#"{"a":"b"}"#, #"["c"]"#, #"["c"]"#),
      (#"{"a":"foo"}"#, "null", "null"), (#"{"a":"foo"}"#, #""bar""#, #""bar""#), (#"{"e":null}"#, #"{"a":1}"#, #"{"e":null,"a":1}"#),
      (#"[1,2]"#, #"{"a":"b","c":null}"#, #"{"a":"b"}"#), ("{}", #"{"a":{"bb":{"ccc":null}}}"#, #"{"a":{"bb":{}}}"#),
    ]
    for (target, patch, result) in cases {
      #expect(MergePatch.apply(json(patch), to: json(target)) == json(result), "\(target) + \(patch)")
    }
  }

  @Test func makesPatchesThatOnlyHaveTheChanges() throws {
    let before = json(#"{"a":1,"b":{"c":2,"d":[1,2]},"e":"x"}"#)
    let after = json(#"{"a":1,"b":{"c":3,"d":[1,2]},"f":true}"#)
    let patch = try #require(MergePatch.diff(from: before, to: after))
    #expect(patch == json(#"{"b":{"c":3},"e":null,"f":true}"#))
    #expect(MergePatch.apply(patch, to: before) == after)
    #expect(MergePatch.diff(from: after, to: after) == nil)
    #expect(MergePatch.diff(from: json("[1]"), to: json("[1,2]")) == json("[1,2]"))
  }

  @Test func sendsOnlyTheTorrentThatChanged() throws {
    let shape = try #require(RemoteTopics.states["update"])
    func torrent(_ number: Int, _ progress: Double) -> JSONValue {
      ["id": .string(id(number)), "name": .string("Film \(number)"), "progress": JSONValue(progress)]
    }
    let many = (0..<1_000).map { torrent($0, 0.5) }
    let before: JSONValue = ["torrents": .array(many), "statistics": ["downloadRate": 100], "labels": [["name": "Films", "count": 1_000]]]
    var changed = many
    changed[500] = torrent(500, 0.75)
    let after: JSONValue = ["torrents": .array(changed), "statistics": ["downloadRate": 200], "labels": [["name": "Films", "count": 1_000]]]

    let patch = try #require(MergePatch.diff(from: shape.flatten(before), to: shape.flatten(after)))
    let expected: JSONValue = ["torrents": ["@items": .object([id(500): ["progress": 0.75]])], "statistics": ["downloadRate": 200]]
    #expect(patch == expected)
    #expect(patch.serialized.count < 200)
    #expect(shape.unflatten(MergePatch.apply(patch, to: shape.flatten(before))) == after)
  }

  @Test func keepsTheOrderAndNoticesRemovals() throws {
    let shape = try #require(RemoteTopics.states["update"])
    let before: JSONValue = ["torrents": [["id": "a"], ["id": "b"], ["id": "c"]]]
    let after: JSONValue = ["torrents": [["id": "c"], ["id": "a"]]]
    let patch = try #require(MergePatch.diff(from: shape.flatten(before), to: shape.flatten(after)))
    #expect(patch["torrents"]?["@items"]?["b"] == .null)
    #expect(shape.unflatten(MergePatch.apply(patch, to: shape.flatten(before))) == after)
    // Without an id of its own for each, a list stays a list.
    let odd: JSONValue = ["torrents": [["id": "a"], ["name": "no id"]]]
    #expect(shape.flatten(odd) == odd)
    let twice: JSONValue = ["torrents": [["id": "a"], ["id": "a"]]]
    #expect(shape.flatten(twice) == twice)
    // Lists inside an object of lists, as feeds have them.
    let feeds = try #require(RemoteTopics.states["feeds"])
    let state: JSONValue = ["feeds": [["id": "f"]], "items": ["f": [["id": "1"], ["id": "2"]]], "isRefreshing": false]
    #expect(feeds.flatten(state)["items"]?["f"]?["@order"] == JSONValue.array(["1", "2"]))
    #expect(feeds.unflatten(feeds.flatten(state)) == state)
  }

  @Test func leavesOutNulls() {
    let value = json(#"{"a":null,"b":{"c":null,"d":1},"e":[null]}"#)
    #expect(value.withoutNulls == json(#"{"b":{"d":1},"e":[null]}"#))
  }
}
