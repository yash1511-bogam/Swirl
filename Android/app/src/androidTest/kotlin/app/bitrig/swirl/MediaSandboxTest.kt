package app.bitrig.swirl

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import app.bitrig.swirl.system.attempt
import app.swirl.bridge.ToolSandbox
import java.io.File
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.security.KeyStore
import java.util.UUID
import java.util.concurrent.TimeUnit
import javax.crypto.KeyGenerator
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Test

/**
 * Shows that a manipulated video that takes FFmpeg over, or a site that takes yt-dlp over, can't read a saved password: whatever
 * runs in their isolated processes can't open the app's files, can't use the key that unlocks the passwords, and can't make
 * connections other than to Swirl's relay. Each refusal has a check beside it that the same works for the app itself, so that
 * none passes only because something wasn't there. Run with `./gradlew :app:connectedDebugAndroidTest` on a phone or an emulator
 * with arm64; the tests with FFmpeg and yt-dlp need the media tools (Scripts/mobile-tools/prepare.sh android).
 */
class MediaSandboxTest {
  private val context: Context = SandboxTestRunner.current.targetContext
  private val marker = "SWIRL-SECRET-" + UUID.randomUUID()
  private val folder = File(context.filesDir, "engine")
  // A subtitle file, so that FFmpeg would copy its words to the output if a playlist that points to it got it opened.
  private val secret = File(folder, "sandbox-test.vtt")
  // Beside the saved passwords (Cloud.vault), with the same rights.
  private val store = File(folder, "sandbox-test.vault")
  private val key = "swirl.sandbox-test"
  private val playlist = File(context.cacheDir, "sandbox-test.m3u8")
  private lateinit var server: ServerSocket
  private lateinit var other: ServerSocket

  @Before
  fun setUp() {
    folder.mkdirs()
    secret.writeText("WEBVTT\n\n00:00.000 --> 00:05.000\n$marker\n")
    store.writeText(marker)
    // A key like the one that wraps the passwords' own key (Vault in SwirlNative.kt).
    KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
      init(
        KeyGenParameterSpec.Builder(key, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT).setKeySize(256)
          .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build())
      generateKey()
    }
    // A stranger's playlist whose only part is one of the app's files.
    playlist.writeText("#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:5\n#EXT-X-MEDIA-SEQUENCE:0\n#EXTINF:5.0,\n${secret.path}\n#EXT-X-ENDLIST\n")
    val loopback = InetAddress.getByName("127.0.0.1")
    server = ServerSocket(0, 8, loopback).apply { soTimeout = 2_000 }
    other = ServerSocket(0, 8, loopback).apply { soTimeout = 2_000 }
  }

  @After
  fun tearDown() {
    for (file in listOf(secret, store, playlist, File(folder, "sandbox-probe"))) file.delete()
    attempt { KeyStore.getInstance("AndroidKeyStore").apply { load(null) }.deleteEntry(key) }
    server.close()
    other.close()
  }

  @Test
  fun theAppItselfReachesAllOfIt() {
    assertTrue(secret.readText().contains(marker))
    assertEquals(marker, store.readText())
    assertTrue(KeyStore.getInstance("AndroidKeyStore").apply { load(null) }.containsAlias(key))
    Socket("127.0.0.1", server.localPort).close()
    assertTrue(accepted(server))
  }

  @Test
  fun theSandboxReachesNoneOfIt() {
    val paths = listOf(secret, store, File(folder, "Cloud.vault"), File(folder, "Library.sqlite"), File(context.dataDir, "shared_prefs/swirl.xml"))
    val results = ToolSandbox.probe(context, paths.map { it.path }, server.localPort, key)
    val report = results.joinToString("\n")
    // Reading, listing and writing for each file, then the key, a connection, a UDP socket and the app's own socket.
    assertEquals(report, paths.size * 3 + 4, results.size)
    for (result in results) assertTrue(result, ": refused (" in result)
    assertFalse(report, accepted(server))
    assertFalse(File(folder, "sandbox-probe").exists())
  }

  @Test
  fun ffmpegRunsInTheSandbox() {
    val result = execute(tool("libffmpegsandbox.so"), "-hide_banner", "-version")
    assertEquals(result.output, 0, result.status)
    assertTrue(result.output, result.output.startsWith("ffmpeg version"))
  }

  @Test
  fun ffmpegOutsideTheSandboxWouldReadTheFile() {
    // How it was before: FFmpeg with the app's rights copies the app's file to whoever made the playlist.
    val result = execute(tool("libffmpeg.so"), *copying())
    assertEquals(result.output, 0, result.status)
    assertTrue(result.output, marker in result.output)
  }

  @Test
  fun ffmpegInTheSandboxCantReadTheFile() {
    val result = execute(tool("libffmpegsandbox.so"), *copying())
    // It says so and goes on with the rest of the playlist, which is nothing. What counts is that none of the file comes out.
    assertTrue(result.output, "Failed to open segment" in result.output)
    assertFalse(result.output, marker in result.output)
  }

  @Test
  fun ffmpegInTheSandboxOnlyReachesTheRelay() {
    // As if the relay were on one port: FFmpeg gets a connection there, through the program that started it.
    val relay = mapOf("http_proxy" to "http://swirl:password@127.0.0.1:${server.localPort}")
    val throughRelay = execute(tool("libffmpegsandbox.so"), "-hide_banner", "-nostdin", "-rw_timeout", "3000000", "-i", "http://example.com/video.mp4", "-f", "null", "-", variables = relay)
    assertNotEquals(throughRelay.output, 0, throughRelay.status)
    assertTrue(throughRelay.output, accepted(server))
    // Anywhere else, such as another program on this device, it gets nothing.
    val direct = execute(
      tool("libffmpegsandbox.so"), "-hide_banner", "-nostdin", "-rw_timeout", "3000000", "-i", "http://127.0.0.1:${other.localPort}/video.mp4", "-f", "null", "-",
      variables = relay + ("no_proxy" to "127.0.0.1"))
    assertNotEquals(direct.output, 0, direct.status)
    assertFalse(direct.output, accepted(other))
  }

  private fun copying() = arrayOf("-hide_banner", "-nostdin", "-allowed_extensions", "ALL", "-f", "hls", "-i", "file:" + playlist.path, "-map", "0", "-c", "copy", "-f", "webvtt", "pipe:1")

  /** A lookup as yt-dlp saves one, whose title is the secret: whatever prints the title has read the file. */
  private fun lookup(file: File) = file.apply {
    parentFile?.mkdirs()
    writeText("""{"id": "sandbox", "title": "$marker", "extractor": "generic", "webpage_url": "https://example.com/", "url": "https://example.com/v.mp4", "ext": "mp4"}""")
  }

  /** What libytdlpsandbox.so needs from MediaRunner: the relay, and a folder of the run's own in the engine's media folder. */
  private fun ytdlpVariables(scratch: File, extra: Map<String, String> = emptyMap()) =
    mapOf("http_proxy" to "http://swirl:password@127.0.0.1:${server.localPort}", "SWIRL_SCRATCH" to scratch.apply { mkdirs() }.path) + extra

  @Test
  fun ytdlpReadsOnlyTheLookupItIsGiven() {
    val media = File(folder, "Media")
    val scratch = File(media, "Scratch/sandbox-test")
    val outside = lookup(File(folder, "sandbox-test.json"))
    val given = lookup(File(media, "Lookups/sandbox-test"))
    try {
      val printing = arrayOf("--ignore-config", "--no-cache-dir", "--skip-download", "--print", "title", "--load-info-json")
      // How it was before: yt-dlp with the app's rights reads any of the app's files it's pointed at.
      val before = execute(tool("libytdlp.so"), *printing, outside.path)
      assertTrue(before.output, marker in before.output)
      // In its sandbox, a file it wasn't given can't be read, even in the engine's folder.
      val refused = execute(tool("libytdlpsandbox.so"), *printing, outside.path, variables = ytdlpVariables(scratch))
      assertNotEquals(refused.output, 0, refused.status)
      assertFalse(refused.output, marker in refused.output)
      // The one it's given it reads, through the program that started it.
      val allowed = execute(tool("libytdlpsandbox.so"), *printing, given.path, variables = ytdlpVariables(scratch, mapOf("SWIRL_READ" to given.path)))
      assertEquals(allowed.output, 0, allowed.status)
      assertTrue(allowed.output, marker in allowed.output)
    } finally {
      outside.delete()
      given.delete()
      scratch.deleteRecursively()
    }
  }

  @Test
  fun ytdlpInTheSandboxOnlyReachesTheRelay() {
    val scratch = File(folder, "Media/Scratch/sandbox-test")
    try {
      val asking = arrayOf("--ignore-config", "--no-cache-dir", "--socket-timeout", "3", "--dump-json", "--")
      val throughRelay = execute(tool("libytdlpsandbox.so"), *asking, "http://example.com/video", variables = ytdlpVariables(scratch))
      assertNotEquals(throughRelay.output, 0, throughRelay.status)
      assertTrue(throughRelay.output, accepted(server))
      // Straight to another program on this device, it gets no connection.
      val direct = execute(
        tool("libytdlpsandbox.so"), *asking, "http://127.0.0.1:${other.localPort}/video", variables = ytdlpVariables(scratch, mapOf("no_proxy" to "127.0.0.1")))
      assertNotEquals(direct.output, 0, direct.status)
      assertFalse(direct.output, accepted(other))
    } finally {
      scratch.deleteRecursively()
    }
  }

  private fun tool(name: String) = File(context.applicationInfo.nativeLibraryDir, name)

  private class Result(val status: Int, val output: String)

  private fun execute(program: File, vararg arguments: String, variables: Map<String, String> = emptyMap()): Result {
    assumeTrue("The media tools aren't in this build: Scripts/mobile-tools/prepare.sh android", program.canExecute())
    ToolSandbox.start(context)
    val process = ProcessBuilder(listOf(program.path) + arguments).redirectErrorStream(true).apply {
      environment()["SWIRL_SANDBOX"] = ToolSandbox.NAME
      // As MediaRunner tells yt-dlp. In the sandboxes it isn't passed on, and they have to do without.
      if (program.name == "libytdlp.so") environment()["LD_LIBRARY_PATH"] = context.applicationInfo.nativeLibraryDir
      environment().putAll(variables)
    }.start()
    process.outputStream.close()
    val output = process.inputStream.bufferedReader().readText()
    assertTrue("${program.name} didn't end", process.waitFor(60, TimeUnit.SECONDS))
    return Result(process.exitValue(), output)
  }

  private fun accepted(server: ServerSocket) = runCatching { server.accept().close() }.isSuccess
}
