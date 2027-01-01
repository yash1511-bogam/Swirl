package app.bitrig.swirl

import app.bitrig.swirl.engine.Activity
import app.bitrig.swirl.engine.Torrent
import app.bitrig.swirl.engine.TorrentFile
import app.bitrig.swirl.engine.TransferCategory
import app.bitrig.swirl.feel.rubber
import app.bitrig.swirl.store.SortKey
import app.bitrig.swirl.system.Change
import app.bitrig.swirl.system.Links
import app.bitrig.swirl.system.Updates
import app.bitrig.swirl.ui.Filter
import app.bitrig.swirl.ui.detail.FileNode
import app.bitrig.swirl.ui.detail.address
import app.bitrig.swirl.ui.detail.rows
import app.bitrig.swirl.ui.sorted
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ListsTest {
  @Test fun filesBecomeATreeWithFoldersFirst() {
    val files = listOf("Part 10.mkv", "Extras/Art/b.png", "Part 2.mkv", "Extras/a.txt").mapIndexed { i, path -> TorrentFile(i, path.split('/'), 100, 0.5) }
    val tree = FileNode.tree(files)
    assertEquals(listOf("Extras", "Part 2.mkv", "Part 10.mkv"), tree.map { it.name })
    assertEquals(200, tree[0].length)
    assertEquals(0.5, tree[0].progress, 0.001)
    assertEquals(setOf(1, 3), tree[0].indices.toSet())
    assertEquals(3, tree.rows(emptySet()).size)
    assertEquals(listOf(0, 1, 1, 0, 0), tree.rows(setOf("/Extras")).map { it.second })
  }

  @Test fun addressesOfPeers() {
    assertEquals("192.0.2.1" to 51413, address(" 192.0.2.1:51413 "))
    assertEquals("2001:db8::1" to 80, address("[2001:db8::1]:80"))
    assertNull(address("192.0.2.1"))
    assertNull(address("host:70000"))
  }

  @Test fun equalTransfersKeepTheirQueueOrder() {
    val all = listOf(Torrent("a", "b", queuePosition = 2), Torrent("b", "A", queuePosition = 1, downloadRate = 5.0), Torrent("c", "c", queuePosition = 0))
    assertEquals(listOf("b", "c", "a"), all.sorted(SortKey.downloadRate, false).map { it.id })
    assertEquals(listOf("b", "a", "c"), all.sorted(SortKey.title, false).map { it.id })
    assertEquals(listOf("a", "b", "c"), all.sorted(SortKey.queue, true).map { it.id })
  }

  @Test fun categoriesSortByTheirNamesAndNoneComesLast() {
    val categories = listOf(TransferCategory("1", "films"), TransferCategory("2", "Books"))
    val all = listOf(
      Torrent("a", queuePosition = 0), Torrent("b", category = "1", queuePosition = 3), Torrent("c", category = "2", queuePosition = 2),
      // One that was removed has no name any more.
      Torrent("d", category = "gone", queuePosition = 1), Torrent("e", category = "1", queuePosition = 4))
    assertEquals(listOf("c", "b", "e", "a", "d"), all.sorted(SortKey.category, false, categories).map { it.id })
    assertEquals(listOf("d", "a", "e", "b", "c"), all.sorted(SortKey.category, true, categories).map { it.id })
  }

  @Test fun filters() {
    assertTrue(Filter.Kind.Downloading.matches(Torrent("a", activity = Activity.downloading)))
    // One that's waiting has a filter of its own, as on the Mac.
    assertFalse(Filter.Kind.Downloading.matches(Torrent("a", activity = Activity.queuedForDownload)))
    assertTrue(Filter.Kind.Paused.matches(Torrent("a", activity = Activity.stopped)))
    assertFalse(Filter.Kind.Active.matches(Torrent("a", activity = Activity.seeding)))
    assertTrue(Filter.Label("x").matches(Torrent("a", labels = listOf("x"))))
  }

  @Test fun onlyReleasesWithAnAppForAndroidCount() {
    fun release(tag: String, vararg files: String, draft: Boolean = false) =
      """{"tag_name":"$tag","draft":$draft,"assets":[${files.joinToString { """{"name":"$it","browser_download_url":"https://example.org/$tag/$it"}""" }}]}"""
    val json = "[${release("v0.31", "Swirl.dmg")},${release("v0.30", "Swirl.dmg", "Swirl.apk")},${release("v0.29", "Swirl.apk")},${release("v0.40", "Swirl.apk", draft = true)}]"
    assertEquals("0.30", Updates.newest(json)?.version)
    assertNull(Updates.newest("[]"))
  }

  @Test fun aVersionInBetweenIsNewerThanTheOneBefore() {
    fun release(tag: String) = """{"tag_name":"$tag","assets":[{"name":"Swirl.apk","browser_download_url":"https://example.org/$tag"}]}"""
    val between = Updates.newest("[${release("v0.20")},${release("v0.21")},${release("v0.21.001")}]")!!
    assertEquals("0.21.001", between.version)
    assertTrue(Updates.isNewer(between, "0.21", 21))
    assertFalse(Updates.isNewer(between, "0.21.001", 22))
    assertTrue(Updates.isNewer(Updates.newest("[${release("v0.21.001")},${release("v0.23")}]")!!, "0.21.001", 22))
  }

  @Test fun theNotesSayWhichBuildItIs() {
    fun release(tag: String, notes: String) = """{"tag_name":"$tag","body":$notes,"assets":[{"name":"Swirl.apk","browser_download_url":"https://example.org/$tag"}]}"""
    val newest = Updates.newest("[${release("v0.21.001", "null")},${release("v0.21.002", "\"Says <!-- build 99 --> itself\\n\\n<!-- build 24 -->\\n\"")}]")!!
    assertEquals("0.21.002", newest.version)
    assertEquals(24, newest.build)
    assertTrue(Updates.isNewer(newest, "0.21.001", 22))
    assertTrue(Updates.isNewer(newest, "0.23", 23))
    assertFalse(Updates.isNewer(newest, "0.21.002", 24))
    assertFalse(Updates.isNewer(newest, "0.25", 25))
  }

  /** How to install it, the build and who wrote it are left out, and wrapped lines belong together. */
  @Test fun theNotesSayWhatsNew() {
    val notes = "Nothing gets lost\n\nUploads carry on\nafter a crash.\n\n- **Links:** they ask\n  first.\n- Files\n\nCo-Authored-By: X <x@example.org>\n\n---\n| Mac | Swirl.dmg |\n\n<!-- build 24 -->\n"
    assertEquals(
      listOf(
        Change(Change.Kind.Title, "Nothing gets lost"), Change(Change.Kind.Text, "Uploads carry on after a crash."),
        Change(Change.Kind.Point, "**Links:** they ask first."), Change(Change.Kind.Point, "Files")),
      Change.all(notes))
    assertEquals(emptyList<Change>(), Change.all(""))
  }

  @Test fun everyNewerVersionIsListedTheNewestFirst() {
    fun release(tag: String, build: Int) = """{"tag_name":"$tag","body":"<!-- build $build -->","assets":[{"name":"Swirl.apk","browser_download_url":"https://example.org/$tag"}]}"""
    val all = Updates.all("[${release("v0.23", 23)},${release("v0.25", 25)},${release("v0.23.1", 24)}]")
    assertEquals(listOf("0.25", "0.23.1", "0.23"), all.map { it.version })
    assertEquals(2, all.count { Updates.isNewer(it, "0.23", 23) })
  }

  @Test fun majorMinorAndPatchVersionsAreFound() {
    fun release(tag: String, build: Int) = """{"tag_name":"$tag","body":"<!-- build $build -->","assets":[{"name":"Swirl.apk","browser_download_url":"https://example.org/$tag"}]}"""
    for (version in listOf("1.0.0", "1.0", "2.1.3", "0.24", "0.23.1", "0.23.001", "0.21.002")) {
      val old = release("v0.23", 23)
      val new = release("v$version", 24)
      for (json in listOf("[$old,$new]", "[$new,$old]")) {
        val newest = Updates.newest(json)!!
        assertEquals(version, newest.version)
        assertTrue(version, Updates.isNewer(newest, "0.23", 23))
        assertFalse(version, Updates.isNewer(newest, version, 24))
      }
    }
  }

  @Test fun aReleaseSaysWhatItsFileHasToBe() {
    val release = Updates.newest("""[{"tag_name":"v0.30","assets":[{"name":"Swirl.apk","size":58625335,"digest":"sha256:AB12","browser_download_url":"https://example.org/Swirl.apk"}]}]""")
    assertEquals(58_625_335L, release?.size)
    assertEquals("ab12", release?.digest)
    val file = java.io.File.createTempFile("swirl", ".apk").apply { writeText("abc"); deleteOnExit() }
    assertEquals("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", Updates.digest(file))
  }

  @Test fun magnetLinks() {
    assertTrue(Links.isMagnet("magnet:?xt=urn:btih:" + "a".repeat(40) + "&dn=Debian%2013"))
    assertFalse(Links.isMagnet("magnet:?xt=urn:btih:short"))
    assertEquals("Debian 13", Links.name("magnet:?xt=urn:btih:abc&dn=Debian%2013"))
  }

  @Test fun rubberResistsMoreAndMore() {
    assertEquals(50f, rubber(50f, 100f), 0f)
    val first = rubber(200f, 100f) - rubber(100f, 100f)
    val second = rubber(300f, 100f) - rubber(200f, 100f)
    assertTrue(first in 1f..99f && second < first)
    assertEquals(-rubber(200f, 100f), rubber(-200f, 100f), 0f)
  }
}
