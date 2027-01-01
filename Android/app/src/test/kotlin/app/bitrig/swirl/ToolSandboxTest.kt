package app.bitrig.swirl

import app.swirl.bridge.ToolSandbox
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.IOException
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * What the app's socket for isolated tools takes from the programs that stand in for FFmpeg and yt-dlp (sandbox.c and
 * ytdlp-sandbox.c), and that a yt-dlp job is only started when it names nothing of the app's but the engine's media folder.
 * The isolation itself needs a device: MediaSandboxTest.
 */
class ToolSandboxTest {
  private val app = listOf("/data/user/0/app.bitrig.swirl", "/data/data/app.bitrig.swirl", "/data/user_de/0/app.bitrig.swirl")
  private val media = "/data/user/0/app.bitrig.swirl/files/engine/Media"
  private val tools = "/data/app/~~x1/app.bitrig.swirl-y2/lib/arm64"

  /** A request as the C programs write it. */
  private fun request(mark: String, arguments: List<String>, environment: List<String>, targets: List<Int>): ByteArray {
    val bytes = ByteArrayOutputStream()
    DataOutputStream(bytes).run {
      write(mark.toByteArray())
      for (texts in listOf(arguments, environment)) {
        writeInt(texts.size)
        for (text in texts) {
          writeInt(text.toByteArray().size)
          write(text.toByteArray())
        }
      }
      writeInt(targets.size)
      for (target in targets) writeInt(target)
      flush()
    }
    return bytes.toByteArray()
  }

  private fun head(bytes: ByteArray) = ToolSandbox.Job.head(DataInputStream(ByteArrayInputStream(bytes)))

  private fun job(arguments: List<String>, environment: List<String>) = head(request("SWY1", arguments, environment, listOf(0, 1, 2, 3)))

  /** What ytdlp-sandbox.c hands on for a download, as MediaRunner names its folders. */
  private val download = UUIDS.first
  private val arguments = listOf(
    "--ignore-config", "--no-plugin-dirs", "--no-update", "--js-runtimes", "quickjs:$tools/libqjs.so", "--ffmpeg-location", "$tools/libffmpegsandbox.so",
    "--cache-dir", "$media/Cache", "--paths", "$media/Unfinished/$download", "--output", "%(title).150B.%(ext)s", "--load-info-json",
    "$media/Lookups/${UUIDS.second}",
  )
  private val environment = listOf(
    "http_proxy=http://mediaTools:secret@127.0.0.1:41000", "LANG=en_US.UTF-8", "SWIRL_SCRATCH=$media/Scratch/${UUIDS.third}",
    "SWIRL_FOLDER=$media/Unfinished/$download", "SWIRL_CACHE=$media/Cache", "SWIRL_READ=$media/Lookups/${UUIDS.second}", "HOME=$media/Scratch/${UUIDS.third}",
    "TMPDIR=$media/Scratch/${UUIDS.third}", "LD_LIBRARY_PATH=$tools", "PATH=/system/bin", "SWIRL_BROKER=3",
  )

  @Test fun eachToolHasItsMark() {
    val ytdlp = head(request("SWY1", listOf("--version"), listOf("LANG=C"), listOf(0, 1, 2, 3)))
    assertEquals("ytdlp", ytdlp.tool)
    assertEquals("yt-dlp", ytdlp.title)
    assertArrayEquals(intArrayOf(0, 1, 2, 3), ytdlp.targets)
    assertEquals(listOf("--version"), ytdlp.arguments.map { String(it) })
    val ffmpeg = head(request("SWF1", listOf("-version"), emptyList(), listOf(0, 1, 2)))
    assertEquals("ffmpeg", ffmpeg.tool)
    assertEquals("FFmpeg", ffmpeg.title)
  }

  @Test fun requestsThatAreWrongAreRefused() {
    for (mark in listOf("SWX1", "swy1", "SWY2", "\u0000\u0000\u0000\u0000")) assertThrows(IOException::class.java) { head(request(mark, emptyList(), emptyList(), emptyList())) }
    // The same number twice, a number out of range, too many descriptors, and more than a request may have.
    assertThrows(IOException::class.java) { head(request("SWY1", emptyList(), emptyList(), listOf(0, 1, 1))) }
    assertThrows(IOException::class.java) { head(request("SWY1", emptyList(), emptyList(), listOf(0, 1024))) }
    assertThrows(IOException::class.java) { head(request("SWY1", emptyList(), emptyList(), List(65) { it })) }
    assertThrows(IOException::class.java) { head(request("SWY1", listOf("x".repeat(256 shl 10), "y"), emptyList(), emptyList())) }
    // Cut off in the middle.
    val whole = request("SWY1", listOf("--version"), emptyList(), listOf(0))
    assertThrows(IOException::class.java) { head(whole.copyOf(whole.size - 2)) }
  }

  @Test fun aDownloadNamesOnlyTheMediaFolder() {
    assertTrue(ToolSandbox.namesOnlyMedia(job(arguments, environment), app))
    // A lookup is all yt-dlp needs, and the tools' own folder isn't the app's data.
    assertTrue(ToolSandbox.namesOnlyMedia(job(listOf("--dump-single-json", "--", "https://example.com/v"), listOf("LD_LIBRARY_PATH=$tools")), app))
  }

  @Test fun theLibraryTheStoreAndTheSettingsNeverReachYtdlp() {
    val engine = "/data/user/0/app.bitrig.swirl/files/engine"
    val wrong = listOf(
      "HOME=$engine", "TMPDIR=/data/user/0/app.bitrig.swirl/cache/engine", "SWIRL_READ=$engine/Library.sqlite", "SWIRL_READ=$engine/Cloud.vault",
      "SWIRL_FOLDER=$media/../Cloud.vault", "SWIRL_FOLDER=$media/./../Library.sqlite", "SWIRL_CACHE=/data/data/app.bitrig.swirl/shared_prefs",
      "SWIRL_SCRATCH=/data/user_de/0/app.bitrig.swirl/files", "SSL_CERT_FILE=$engine/../certificates.pem", "SWIRL_FOLDER=${media}Elsewhere/x",
    )
    for (variable in wrong) assertFalse(variable, ToolSandbox.namesOnlyMedia(job(arguments, environment + variable), app))
    for (argument in listOf("$engine/Library.sqlite", "file:$engine/Cloud.vault", "--paths=$engine", "/data/data/app.bitrig.swirl/files/engine/Media/../x")) {
      assertFalse(argument, ToolSandbox.namesOnlyMedia(job(arguments + argument, environment), app))
    }
  }

  private companion object {
    val UUIDS = Triple("5D1F8A60-3C2B-4E7A-9C11-2B8E0F6D4A01", "0B7E2F44-91AA-4D3C-8E5B-6F2C1D9A7E02", "A3C9E1B2-7D4F-4A6B-9E8C-1F2D3C4B5A03")
  }
}
