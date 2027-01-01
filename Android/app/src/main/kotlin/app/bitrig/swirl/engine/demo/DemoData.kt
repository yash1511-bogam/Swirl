package app.bitrig.swirl.engine.demo

import app.bitrig.swirl.engine.*
import app.bitrig.swirl.store.Swirl
import kotlinx.serialization.json.JsonPrimitive
import java.security.MessageDigest
import java.util.Base64
import kotlin.math.cos
import kotlin.math.max
import kotlin.math.sin
import kotlin.random.Random

/** The same sample transfers as the Mac app's, for trying and testing the app without the engine. */
internal object DemoData {
  fun now() = System.currentTimeMillis() / 1000.0

  fun hash(text: String): String =
    MessageDigest.getInstance("SHA-1").digest(text.toByteArray()).joinToString("") { "%02x".format(it) }

  fun torrent(
    index: Int, name: String, activity: Activity, progress: Double, size: Long, down: Double = 0.0, up: Double = 0.0, seeds: Int = 0,
    peers: Int = 0, swarm: Pair<Int, Int>? = null, ratio: Double = 0.0, labels: List<String> = emptyList(),
    trackers: List<String> = listOf("tracker.opentrackr.org"), error: String? = null, check: Double? = null, folder: String = "",
    destination: String? = null,
  ): Torrent {
    val id = hash(name)
    val completed = (size * progress).toLong()
    return Torrent(
      id = id, name = name, activity = activity, hasMetadata = activity != Activity.fetchingMetadata, progress = progress,
      checkProgress = check, wantedSize = size, totalSize = size, completedSize = completed, downloadRate = down, uploadRate = up,
      eta = if (down > 0) (size - completed) / down else null, connectedSeeds = seeds, connectedPeers = peers,
      swarmSeeds = swarm?.first, swarmLeechers = swarm?.second, uploadedTotal = (completed * ratio).toLong(), downloadedTotal = completed,
      ratio = ratio, addedDate = now() - index * 86_400 * 1.7, completedDate = if (progress >= 1) now() - index * 3_600 * 5 else null,
      savePath = folder, errorMessage = error, labels = labels, trackerHosts = trackers, queuePosition = index,
      availability = if (activity == Activity.downloading) 3.42 else 12.0, infoHashV1 = id,
      infoHashV2 = if (index % 2 == 0) id + id.take(24) else null, version = if (index % 2 == 0) "hybrid" else "v1",
      magnetURI = "magnet:?xt=urn:btih:$id", priority = listOf(8, 4, 2, 1)[index % 4], isComplete = progress >= 1, destination = destination,
    )
  }

  fun torrents(folder: String): List<Torrent> = listOf(
    torrent(0, "Ubuntu 26.04 LTS Desktop (arm64)", Activity.downloading, 0.724, 6_420_000_000, 18_400_000.0, 1_240_000.0, 38, 12, 2_841 to 312, 0.08, listOf("Linux"), folder = folder),
    torrent(1, "Blender Studio – Open Movie Collection", Activity.downloading, 0.413, 21_800_000_000, 6_300_000.0, 410_000.0, 17, 24, 406 to 189, 0.02, listOf("Video"), listOf("tracker.example.org"), folder = folder)
      // A copy goes to the cloud from what's saved here, slower than the download.
      .let { it.copy(sending = SendingProgress(sentSize = 5_120_000_000, totalSize = it.wantedSize, rate = 1_900_000.0, eta = (it.wantedSize - 5_120_000_000) / 1_900_000.0, keepsCopy = true)) },
    torrent(2, "Fedora Workstation 44 Live", Activity.seeding, 1.0, 2_340_000_000, up = 2_100_000.0, peers = 9, swarm = 1_204 to 87, ratio = 0.62, labels = listOf("Linux"), folder = folder),
    torrent(3, "Big Buck Bunny (4K, 60 fps)", Activity.paused, 0.182, 7_900_000_000, swarm = 88 to 12, labels = listOf("Video"), folder = folder),
    torrent(4, "Debian 13 netinst", Activity.seeding, 1.0, 784_000_000, up = 320_000.0, peers = 3, swarm = 930 to 44, ratio = 4.12, labels = listOf("Linux"), folder = folder),
    torrent(5, "Internet Archive – Public Domain Audiobooks", Activity.fetchingMetadata, 0.0, 0, peers = 4, folder = folder),
    torrent(6, "Arch Linux 2026.12.01", Activity.queuedForDownload, 0.0, 1_310_000_000, swarm = 512 to 33, labels = listOf("Linux"), folder = folder),
    torrent(7, "Sintel (2010) 1080p", Activity.checking, 0.66, 1_120_000_000, check = 0.66, folder = folder),
    torrent(8, "NASA Earth Observatory Imagery", Activity.stopped, 1.0, 48_200_000_000, ratio = 0.71, trackers = listOf("academictorrents.com"), folder = folder),
    torrent(9, "OpenStreetMap Planet Extract", Activity.error, 0.31, 72_400_000_000, trackers = listOf("academictorrents.com"), error = "The disk is full. Free some space, then resume.", folder = folder),
    // Pictures for the stores have nothing in them that went wrong.
  ).filter { it.activity != Activity.error || !Swirl.demoIsForStores }

  fun files(torrent: Torrent): List<TorrentFile> {
    val video = torrent.name.contains("Bunny") || torrent.name.contains("Movie") || torrent.name.contains("Sintel")
    val paths = listOf(
      listOf(torrent.name + if (video) ".mp4" else ".iso"), listOf("Extras", "Release Notes.pdf"), listOf("Extras", "SHA256SUMS"),
      listOf("Extras", "Wallpapers", "Aurora.heic"), listOf("Extras", "Wallpapers", "Meadow.heic"))
    val sizes = listOf(max(torrent.wantedSize - 40_000_000, 0), 2_400_000, 1_200, 18_000_000, 19_600_000)
    return paths.mapIndexed { index, path ->
      TorrentFile(index, path, sizes[index], if (index == 2) 1.0 else torrent.progress, if (index == 4) 0 else if (index == 1) 6 else 4)
    }
  }

  private val clients = listOf("qBittorrent 5.1.2", "Transmission 4.1", "libtorrent 2.0.11", "Deluge 2.2", "µTorrent 3.6", "BiglyBT 4.0")

  fun pieceLength(size: Long): Long {
    var length = 1L shl 20
    while (size / length > 600) length *= 2
    return length
  }

  /** Together they're as large as the torrent. Only the last one may be smaller. */
  fun pieceCount(size: Long): Int = pieceLength(size).let { ((size + it - 1) / it).toInt() }.coerceAtLeast(1)

  fun details(torrent: Torrent, files: List<TorrentFile>, trackers: List<Tracker>): Details {
    // Always the same ones, as many as the progress says, and few enough that the map has a tile for each.
    val random = Random(26)
    val pieceLength = pieceLength(torrent.wantedSize)
    val count = pieceCount(torrent.wantedSize)
    val order = (0 until count).shuffled(random)
    val done = (count * torrent.progress).toInt()
    val have = BooleanArray(count).also { have -> order.take(done).forEach { have[it] = true } }
    val coming = if (torrent.activity == Activity.downloading) order.drop(done).take(14).associateWith { random.nextDouble(0.1, 0.9) } else emptyMap()
    val bits = ByteArray((count + 7) / 8)
    have.forEachIndexed { i, it -> if (it) bits[i / 8] = (bits[i / 8].toInt() or (0x80 shr (i % 8))).toByte() }
    return Details(
      snapshot = torrent, files = files,
      peers = if (!torrent.activity.isActive) emptyList() else (0 until 8).map { i ->
        Peer(
          JsonPrimitive("203.0.113.${20 + i * 7}:${51_000 + i * 13}"), clients[i % clients.size], if (i < 3) 1.0 else i / 9.0,
          if (i < 5) torrent.downloadRate / (i + 2) else 0.0, if (i > 2) torrent.uploadRate / (i + 1) else 0.0, i % 3 != 2, i < 3,
          listOf("DE", "DEIH", "D", "uEX", "UEL", "U", "E", "EX")[i], isUTP = i % 3 != 1)
      },
      trackers = trackers,
      pieces = Pieces(
        count, pieceLength, done, Base64.getEncoder().encodeToString(bits), List(count) { random.nextInt(1, 41) }, coming),
      events = listOf(
        Event(now() - 40, Event.Kind.info, "Piece 212 verified"),
        Event(now() - 300, Event.Kind.warning, "Tracker torrent.example.org timed out"),
        Event(now() - 900, Event.Kind.info, "Started"), Event(now() - 960, Event.Kind.info, "Added")),
      speedHistory = List(120) { i ->
        val at = if (Swirl.demoIsForStores) i.toDouble() else i + now() / 2.5
        SpeedSample(now() + (i - 120) * 2.5, torrent.downloadRate * (0.75 + 0.25 * sin(at / 9)), torrent.uploadRate * (0.8 + 0.2 * cos(at / 7)))
      },
      comment = "Official release image.", createdBy = "mktorrent 1.1", creationDate = now() - 86_400 * 12, pieceLength = pieceLength,
      contentUrl = "file://${torrent.savePath}/${torrent.name}")
  }

  fun trackers(torrent: Torrent) = listOf(
    Tracker(
      "udp://tracker.opentrackr.org:1337/announce", 0, Tracker.State.working, torrent.swarmSeeds, torrent.swarmLeechers, 74, now() - 300,
      now() + 1_500, 0.084, downloaded = 1_204,
      // Announced to over IPv4 and IPv6 each by itself.
      families = listOf(
        TrackerFamily("ipv4", Tracker.State.working, torrent.swarmSeeds, torrent.swarmLeechers, 61, now() - 300, now() + 1_500, 0.084),
        TrackerFamily("ipv6", Tracker.State.working, null, null, 13, now() - 290, now() + 1_510, 0.091))),
    Tracker("https://torrent.example.org/announce", 1, Tracker.State.failed, message = "Connection timed out"))

  /** As fast as in the samples of the iPhone and the Mac, so that the totals are the same everywhere. */
  const val MEDIA_RATE = 9_400_000.0

  fun media(folder: String): List<MediaItem> = listOf(
    MediaItem(
      "m1", "https://example.org/big-buck-bunny", "Big Buck Bunny – 60 fps 4K", "Blender Studio", 635.0, folder = folder, state = MediaItem.State.downloading,
      fraction = 0.58, receivedBytes = 181_000_000, totalBytes = 312_976_000, bytesPerSecond = MEDIA_RATE, eta = 14.0, stream = "demo",
      thumbnail = "https://i.ytimg.com/vi/aqz-KE-bpKQ/hqdefault.jpg"),
    MediaItem(
      "m2", "https://example.org/2", "Sprite Fright – Soundtrack", "Blender Studio", 214.0, options = MediaOptions(kind = MediaKind.audio),
      folder = folder, state = MediaItem.State.converting, fraction = 1.0, receivedBytes = 8_100_000, totalBytes = 8_100_000,
      thumbnail = "https://i.ytimg.com/vi/_cMxraX_5RE/hqdefault.jpg"),
    MediaItem(
      "m3", "https://example.org/3", "Spring – Open Movie", "Blender Studio", 464.0, folder = folder, state = MediaItem.State.finished,
      fraction = 1.0, totalBytes = 148_300_000, file = "$folder/Spring.mp4", thumbnail = "https://i.ytimg.com/vi/WhWc3b3KhnY/hqdefault.jpg"),
    MediaItem(
      "m4", "https://example.org/4", "A Private Video", folder = folder, state = MediaItem.State.failed,
      errorMessage = "The site only shows this to people who are signed in."),
  ).filter { it.state != MediaItem.State.failed || !Swirl.demoIsForStores }

  private const val ACCOUNT = "00000000-0000-0000-0000-00000000C10D"
  val account =
    if (Swirl.demoIsForStores) CloudAccount(ACCOUNT, CloudProvider.sftp, "My Storage", 0.0, mapOf("host" to "files.example.org"))
    else CloudAccount(ACCOUNT, CloudProvider.backblaze, "Backblaze B2", 0.0, mapOf("bucket" to "home-videos"))

  fun cloudItems() = listOf(
    CloudItem("Films", true), CloudItem("Music", true), CloudItem("Linux Images", true),
    CloudItem("Sintel.mp4", size = 129_241_752, modified = now() - 90_000),
    CloudItem("Big Buck Bunny.mkv", size = 276_134_947, modified = now() - 600_000),
    CloudItem("Spring – Soundtrack.flac", size = 48_312_004, modified = now() - 3_000_000),
    CloudItem("readme.txt", size = 1_204, modified = now() - 9_000_000), CloudItem("Films/Open Movies", true))

  fun feeds(): FeedState {
    val linux = Feed("f1", "https://example.org/linux/rss", "Linux Releases", "desktop arm64", now() - 600)
    val films = Feed("f2", "https://example.org/films/rss", "Open Movies", "", now() - 600)
    fun item(feed: Feed, i: Int, title: String, size: Long, read: Boolean = false, done: Boolean = false) = FeedItem(
      "${feed.id}-$i", feed.id, title, "https://example.org/$i", "https://example.org/$i.torrent", now() - i * 9_400, size, read, done)
    return FeedState(
      listOf(linux, films),
      mapOf(
        linux.id to listOf(
          item(linux, 1, "Ubuntu 26.04 LTS Desktop (arm64)", 6_420_000_000, true, true), item(linux, 2, "Fedora Workstation 44 Live", 2_340_000_000, done = true),
          item(linux, 5, "Arch Linux 2026.12.01", 1_310_000_000, done = true), item(linux, 9, "openSUSE Tumbleweed Snapshot 20261220", 4_800_000_000, true)),
        films.id to listOf(
          item(films, 3, "Sprite Fright (4K HDR)", 3_100_000_000), item(films, 7, "Charge – Open Movie 1080p", 612_000_000, true),
          item(films, 12, "Cosmos Laundromat 2K", 980_000_000, true))))
  }

  fun mediaInfo(url: String) = MediaInfo(
    title = if ("list" in url) "Blender Open Movies" else if (Swirl.demoIsForStores) "Big Buck Bunny – 60 fps 4K" else "Charge – Blender Open Movie",
    author = "Blender Studio", duration = if (Swirl.demoIsForStores) 635.0 else 255.0, thumbnail = "https://i.ytimg.com/vi/aqz-KE-bpKQ/hqdefault.jpg".takeIf { Swirl.demoIsForStores },
    qualities = listOf(
      MediaInfo.Quality(2160, 60, 612_000_000), MediaInfo.Quality(1440, 60, 318_000_000), MediaInfo.Quality(1080, 60, 164_000_000),
      MediaInfo.Quality(720, 30, 82_000_000), MediaInfo.Quality(480, 30, 41_000_000), MediaInfo.Quality(360, 30, 22_000_000)),
    compatibleHeight = 1080,
    entries = if ("list" !in url) emptyList() else List(12) { MediaInfo.Entry("$url&v=$it", "Open Movie ${it + 1}") })
}
