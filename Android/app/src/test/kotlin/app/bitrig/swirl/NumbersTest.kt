package app.bitrig.swirl

import app.bitrig.swirl.engine.Activity
import app.bitrig.swirl.engine.MediaItem
import app.bitrig.swirl.engine.Pieces
import app.bitrig.swirl.engine.demo.DemoData
import app.bitrig.swirl.system.Amount
import app.bitrig.swirl.system.SizeUnit
import app.bitrig.swirl.system.keepingUnits
import app.bitrig.swirl.ui.Filter
import app.bitrig.swirl.ui.detail.tile
import app.bitrig.swirl.ui.parts.shorter
import app.bitrig.swirl.ui.transfers.Moving
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NumbersTest {
  @Test fun everythingArrivesWithTheSlowestAtTheEarliest() {
    val fast = DemoData.torrent(0, "Fast", Activity.downloading, 0.5, 2_000_000_000, down = 100_000_000.0)
    val slow = DemoData.torrent(1, "Slow", Activity.downloading, 0.1, 1_000_000_000, down = 1_000_000.0)
    assertEquals(900.0, Moving.of(listOf(fast, slow), emptyList()).eta!!, 0.5)
    // One that has stopped for a moment doesn't say anything about the others.
    val stuck = DemoData.torrent(2, "Stuck", Activity.downloading, 0.5, 1_000_000_000)
    assertEquals(15.0, Moving.of(listOf(fast, stuck), emptyList()).eta!!, 0.5)
    assertNull(Moving.of(listOf(stuck), emptyList()).eta)
  }

  @Test fun uploadsAndWhatIsConvertedSayWhatTheyAre() {
    val seed = DemoData.torrent(0, "Seed", Activity.seeding, 1.0, 1_000_000_000, up = 2_000_000.0, ratio = 0.62)
    val song = MediaItem("m", "https://example.org/m", "Song", state = MediaItem.State.converting, fraction = 1.0)
    val items = Moving.of(listOf(seed), listOf(song)).items
    assertEquals(0.62, items.first { it.isUpload }.ratio!!, 0.0)
    assertTrue(items.first { it.id == "m" }.isConverting)
    assertNull(items.first { it.id == "m" }.eta)
  }

  @Test fun whatIsQueuedIsNotDownloading() {
    val queued = DemoData.torrent(0, "Queued", Activity.queuedForDownload, 0.0, 1_000)
    assertFalse(Filter.Kind.Downloading.matches(queued))
    assertTrue(Filter.Kind.Queued.matches(queued))
    assertTrue(Filter.Kind.Downloading.matches(queued.copy(activity = Activity.fetchingMetadata)))
  }

  @Test fun aTileOnlySaysThatSomethingIsDownloadedIfItIs() {
    val pieces = Pieces(6, 1, 3, availability = List(6) { 2 }, downloading = mapOf(5 to 0.4))
    val have = setOf(0, 1, 2)
    val tiles = List(3) { pieces.tile(it, 3, have::contains) }
    assertEquals(listOf(1.0, 0.5, 0.0), tiles.map { it.owned })
    assertEquals(listOf(false, false, true), tiles.map { it.isComing })
    assertEquals(listOf(1.0, 1.0, 1.0), tiles.map { it.copies })
    // With a tile for each piece there's nothing in between.
    assertTrue(List(6) { pieces.tile(it, 6, have::contains) }.all { it.owned == 0.0 || it.owned == 1.0 })
  }

  @Test fun sampleMapsAgreeWithTheProgress() {
    for (progress in listOf(0.0, 0.182, 0.724, 1.0)) for (size in listOf(784_000_000L, 6_420_000_000, 21_800_000_000)) {
      val count = DemoData.pieceCount(size)
      val length = DemoData.pieceLength(size)
      assertTrue("$count", count in 1..601)
      assertTrue(count * length >= size && (count - 1) * length < size)
      val torrent = DemoData.torrent(0, "Sample", if (progress < 1) Activity.downloading else Activity.seeding, progress, size)
      val pieces = DemoData.details(torrent, emptyList(), emptyList()).pieces!!
      val bits = java.util.Base64.getDecoder().decode(pieces.have).sumOf { Integer.bitCount(it.toInt() and 0xFF) }
      assertEquals((count * progress).toInt(), pieces.verified)
      assertEquals(pieces.verified, bits)
      assertEquals(count, pieces.pieceCount)
      assertEquals(pieces, DemoData.details(torrent, emptyList(), emptyList()).pieces)
    }
  }

  @Test fun sizesAreWrittenAsOnTheIPhone() {
    val expected = mapOf(
      0L to Amount(0.0, SizeUnit.Byte), 512L to Amount(512.0, SizeUnit.Byte), 851_400L to Amount(851.0, SizeUnit.Kilobyte), 999_600L to Amount(1.0, SizeUnit.Megabyte),
      1_240_000L to Amount(1.2, SizeUnit.Megabyte), 18_460_000L to Amount(18.5, SizeUnit.Megabyte), 312_976_000L to Amount(313.0, SizeUnit.Megabyte),
      999_960_000L to Amount(1.0, SizeUnit.Gigabyte), 6_420_000_000L to Amount(6.42, SizeUnit.Gigabyte), 21_800_000_000L to Amount(21.8, SizeUnit.Gigabyte),
      1_840_000_000_000L to Amount(1.84, SizeUnit.Terabyte))
    expected.forEach { (bytes, amount) -> assertEquals(amount, Amount.of(bytes)) }
  }

  @Test fun whatMattersLeastIsLeftOutFirst() {
    assertEquals(listOf("58% · 181 MB of 313 MB · 3.4 MB/s", "58% · 3.4 MB/s", "58%"), shorter(listOf("58%", "181 MB of 313 MB", "3.4 MB/s"), listOf(1, 2)))
    assertEquals(listOf("7:44 · 148.3 MB", "7:44"), shorter(listOf(null, "7:44", "148.3 MB"), listOf(2)))
  }

  @Test fun numbersStayWithTheirUnits() {
    assertEquals("181\u00A0MB of 313\u00A0MB · 58\u00A0% · 9.4\u00A0MB/s", "181 MB of 313 MB · 58 % · 9.4 MB/s".keepingUnits())
    assertEquals("Big Buck Bunny\u00A0– 60\u00A0fps 4K", "Big Buck Bunny – 60 fps 4K".keepingUnits())
  }
}
