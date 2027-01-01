package app.bitrig.swirl.system

import android.Manifest
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.system.ErrnoException
import android.system.OsConstants
import androidx.annotation.StringRes
import androidx.core.content.FileProvider
import app.bitrig.swirl.BuildConfig
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.engine.TrafficKind
import app.bitrig.swirl.store.Prefs
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.ListSerializer
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.net.URL
import java.net.URLConnection
import java.security.MessageDigest

/**
 * A newer version, and where to get it.
 * @param digest What the file's SHA-256 has to be, if it's known.
 * @param changes What's new in it.
 */
data class Release(val version: String, val build: Int, val download: String, val size: Long = 0, val digest: String? = null, val changes: List<Change> = emptyList())

/** A part of a release's notes, which can have **bold** words. */
data class Change(val kind: Kind, val text: String) {
  enum class Kind { Title, Text, Point }

  companion object {
    private val hidden = Regex("<!--.*?-->")

    /** What the notes say about the version. How to install it comes after a line, and nobody who has Swirl needs that. The same rules as `AppRelease.changes`. */
    fun all(notes: String): List<Change> {
      val result = mutableListOf<Change>()
      var isOpen = false
      for (line in notes.replace(hidden, "").lineSequence()) {
        val text = line.trim()
        when {
          text == "---" -> break
          text.isEmpty() || text.startsWith("Co-Authored-By:") -> { isOpen = false; continue }
          text.startsWith("- ") || text.startsWith("* ") -> result += Change(Kind.Point, text.drop(2))
          // The notes are wrapped, like every text in a commit.
          isOpen -> result[result.lastIndex] = result.last().let { it.copy(text = "${it.text} $text") }
          else -> result += Change(if (result.isEmpty()) Kind.Title else Kind.Text, text)
        }
        isOpen = true
      }
      return result
    }
  }
}

/** How far a newer version has come. */
sealed interface UpdateStep {
  data object Found : UpdateStep
  data class Loading(val received: Long, val total: Long) : UpdateStep
  data object Checking : UpdateStep
  data object Ready : UpdateStep
  data class Failed(@param:StringRes val reason: Int?, val message: String = "") : UpdateStep
}

/** @param newer Every version that's newer than this one, the newest first, for what's new in them. */
data class Update(val release: Release, val step: UpdateStep = UpdateStep.Found, val newer: List<Release> = listOf(release))

/** The server answered, but not with what was asked for. */
private class Refused(code: Int) : IOException("HTTP $code")

/** Why a downloaded file isn't installed. */
private class Unusable(@param:StringRes val reason: Int) : Exception()

/**
 * Finds Swirl's newest version for Android on GitHub, downloads it and hands it to Android, which asks before it installs anything. A version for a
 * store leaves all of this to the store. Both go the way the route says for app updates, and wait while it isn't there.
 */
object Updates {
  private const val PAUSE = 6 * 60 * 60 * 1000L
  private const val TYPE = "application/vnd.android.package-archive"
  /** Twenty releases with their notes are far less. */
  private const val FEED_LIMIT = 8 * 1024 * 1024
  private val found = MutableStateFlow<Update?>(null)
  private val asking = MutableStateFlow(false)
  private var job: Job? = null
  private var hasChecked = false

  val isOffered = BuildConfig.UPDATES_ITSELF
  val available: StateFlow<Update?> = found
  /** Whether a new version has just arrived, and Android should ask about it as soon as Swirl is in front. */
  val asks: StateFlow<Boolean> = asking

  @Serializable
  private data class Asset(val name: String = "", val browser_download_url: String = "", val size: Long = 0, val digest: String? = null)

  @Serializable
  private data class Entry(val tag_name: String = "", val body: String? = null, val draft: Boolean = false, val prerelease: Boolean = false, val assets: List<Asset> = emptyList())

  // Finding one

  /** Looks when Swirl was started, and then if it hasn't for a while. */
  suspend fun checkSometimes(context: Context, prefs: Prefs) {
    if (!isOffered) return
    withContext(Dispatchers.IO) { tidy(context, BuildConfig.VERSION_CODE + 1) }
    if (prefs.values.checksForUpdates && (!hasChecked || System.currentTimeMillis() - prefs.values.lastUpdateCheck > PAUSE)) check(context, prefs)
  }

  suspend fun check(context: Context, prefs: Prefs): Result<Release?> = withContext(Dispatchers.IO) {
    runCatching {
      val newer = all(fetch(context)).filter { isNewer(it, BuildConfig.VERSION_NAME, BuildConfig.VERSION_CODE) }
      val newest = newer.firstOrNull()
      prefs.update { copy(lastUpdateCheck = System.currentTimeMillis()) }
      // It may have been downloaded the last time Swirl was open.
      val isHere = newest != null && file(context, newest).exists()
      hasChecked = true
      found.update { old ->
        when {
          newest == null -> null
          // One that's on its way stays as it is.
          old?.release?.build == newest.build && old.step !is UpdateStep.Failed -> old
          else -> Update(newest, if (isHere) UpdateStep.Ready else UpdateStep.Found, newer)
        }
      }
      newest
    }
  }

  private suspend fun fetch(context: Context): String = RoutedHttp.load(context, TrafficKind.AppUpdates, URL(BuildConfig.UPDATE_FEED)) { connection ->
    connection.waitsAtMost()
    connection.setRequestProperty("Accept", "application/vnd.github+json")
    if (connection.responseCode != 200) throw Refused(connection.responseCode)
    connection.inputStream.use { it.readUpTo(FEED_LIMIT) }.decodeToString()
  }

  /**
   * Whether something went wrong on the way, which people can do something about, and not at the server, with the storage or because the
   * privacy settings don't let it go now, which says why by itself.
   */
  fun isOffline(problem: Throwable) =
    problem is IOException && problem !is Refused && problem !is RouteClosed && (problem.cause as? ErrnoException)?.errno != OsConstants.ENOSPC

  private fun URLConnection.waitsAtMost() {
    connectTimeout = 15_000
    readTimeout = 15_000
  }

  /** Only releases with an app for Android count: some are for the Mac alone. */
  internal fun newest(json: String): Release? = all(json).firstOrNull()

  /** The latest releases, the newest first. */
  internal fun all(json: String): List<Release> =
    EngineClient.json.decodeFromString(ListSerializer(Entry.serializer()), json).filter { !it.draft && !it.prerelease }.mapNotNull { entry ->
      val file = entry.assets.firstOrNull { it.name.endsWith(".apk") } ?: return@mapNotNull null
      // A tag that isn't a version, such as "latest", is no release of Swirl.
      val version = entry.tag_name.removePrefix("v").takeIf { versioned.matches(it) } ?: return@mapNotNull null
      // The notes say which build it is, in a last line that isn't shown. Up to 0.21.001 it was only in the version.
      val build = (noted.findAll(entry.body.orEmpty()).lastOrNull() ?: numbered.matchEntire(version))?.groupValues?.get(1)?.toIntOrNull()?.takeIf { it > 0 } ?: return@mapNotNull null
      Release(version, build, file.browser_download_url, file.size, file.digest?.takeIf { it.startsWith("sha256:") }?.removePrefix("sha256:")?.lowercase(), Change.all(entry.body.orEmpty()))
    }.sortedWith(compareByDescending<Release> { it.build }.thenByDescending { after(it.version) })

  private val noted = Regex("<!-- build (\\d+) -->")
  private val versioned = Regex("\\d{1,9}(?:\\.\\d{1,9}){0,5}")
  private val numbered = Regex("0\\.(\\d+)(?:\\.(\\d+))?")

  /** The last part of a version such as 0.30.001, and 0 for 0.30. */
  private fun after(version: String) = numbered.matchEntire(version)?.groupValues?.get(2)?.toIntOrNull() ?: 0

  internal fun isNewer(release: Release, version: String, build: Int) = release.build > build || release.build == build && after(release.version) > after(version)

  // Downloading it

  /** Downloads the new version, and then lets Android ask whether to install it. */
  fun load(context: Context, scope: CoroutineScope) {
    val release = found.value?.release ?: return
    if (job?.isActive == true) return
    val app = context.applicationContext
    job = scope.launch {
      try {
        show(release, UpdateStep.Loading(0, release.size))
        withContext(Dispatchers.IO) {
          tidy(app, release.build)
          val part = File(folder(app), "${release.build}.part")
          fetch(app, release, part)
          show(release, UpdateStep.Checking)
          try {
            verify(app, part, release)
          } catch (e: Unusable) {
            part.delete()
            throw e
          }
          if (!part.renameTo(file(app, release))) throw IOException(part.name)
        }
        show(release, UpdateStep.Ready)
        asking.value = true
      } catch (e: CancellationException) {
        throw e
      } catch (e: Unusable) {
        show(release, UpdateStep.Failed(e.reason))
      } catch (e: IOException) {
        // What has arrived is kept, and trying again carries on from there.
        show(release, UpdateStep.Failed(R.string.check_internet.takeIf { isOffline(e) }, e.localizedMessage.orEmpty()))
      }
    }
  }

  /** What has arrived is kept for the next time. */
  fun stop() {
    job?.cancel()
    // A connection that hangs only notices later, which nobody has to wait for.
    found.update { if (it?.step is UpdateStep.Loading) it.copy(step = UpdateStep.Found) else it }
  }

  private fun show(release: Release, step: UpdateStep) = found.update { if (it?.release?.build == release.build) it.copy(step = step) else it }

  private suspend fun fetch(context: Context, release: Release, part: File) {
    val had = part.length()
    if (release.size > 0 && had == release.size) return
    val loading = currentCoroutineContext()[Job]
    RoutedHttp.load(context, TrafficKind.AppUpdates, URL(release.download)) { connection ->
      connection.waitsAtMost()
      if (had > 0) connection.setRequestProperty("Range", "bytes=$had-")
      val answer = connection.responseCode
      if (answer != 200 && answer != 206) {
        part.delete()
        throw Refused(answer)
      }
      val carriesOn = answer == 206
      var received = if (carriesOn) had else 0
      val total = release.size.takeIf { it > 0 } ?: (received + connection.contentLengthLong.coerceAtLeast(0))
      var shown = 0L
      connection.inputStream.use { from ->
        FileOutputStream(part, carriesOn).use { to ->
          val buffer = ByteArray(64 * 1024)
          while (true) {
            val count = from.read(buffer)
            // Whoever stopped it may have started it again by now, and then the file belongs to that one.
            loading?.ensureActive()
            if (count < 0) break
            to.write(buffer, 0, count)
            received += count
            val now = System.nanoTime()
            if (now - shown > 100_000_000) {
              shown = now
              show(release, UpdateStep.Loading(received, total))
            }
          }
        }
      }
      if (received < total) throw IOException("$received / $total")
    }
  }

  // Checking it

  /** It has to be complete, newer and from the same maker. Android looks at the last two again, but says less about what's wrong. */
  private fun verify(context: Context, file: File, release: Release) {
    if (release.digest != null && digest(file) != release.digest) throw Unusable(R.string.update_damaged)
    val packages = context.packageManager
    val new = packages.getPackageArchiveInfo(file.path, PackageManager.GET_SIGNING_CERTIFICATES) ?: throw Unusable(R.string.update_damaged)
    val old = packages.getPackageInfo(context.packageName, PackageManager.GET_SIGNING_CERTIFICATES)
    refusal(new.packageName, new.longVersionCode, context.packageName, BuildConfig.VERSION_CODE.toLong(), signers(old), signers(new))?.let { throw Unusable(it) }
  }

  /**
   * Why a file may not replace this version, or null if it may: it has to be Swirl, have a higher version code, and be signed by the same
   * maker. Android itself refuses an older version code and another maker, but it would put the same version in again.
   */
  @StringRes
  internal fun refusal(name: String?, code: Long, ownName: String, ownCode: Long, before: Set<String>, after: Set<String>): Int? = when {
    name != ownName || code <= ownCode -> R.string.update_damaged
    before.isNotEmpty() && after.isNotEmpty() && before != after -> R.string.update_other_key
    else -> null
  }

  private fun signers(info: PackageInfo): Set<String> = info.signingInfo?.apkContentsSigners.orEmpty().map { it.toCharsString() }.toSet()

  internal fun digest(file: File): String {
    val sum = MessageDigest.getInstance("SHA-256")
    file.inputStream().use { from ->
      val buffer = ByteArray(256 * 1024)
      while (true) {
        val count = from.read(buffer)
        if (count < 0) break
        sum.update(buffer, 0, count)
      }
    }
    return sum.digest().joinToString("") { "%02x".format(it) }
  }

  // Installing it

  /** Whether Android already lets Swirl ask for this. If not, it leads to the place where that's allowed. */
  fun mayInstall(context: Context) = context.packageManager.canRequestPackageInstalls()

  /** Android asks, installs it and offers to open it again. */
  fun install(context: Context) {
    asking.value = false
    val update = found.value?.takeIf { it.step == UpdateStep.Ready } ?: return
    val file = file(context, update.release)
    if (!file.exists()) return show(update.release, UpdateStep.Found).let {}
    // Swirl may have been updated another way since this one arrived. Then it's the same version or an older one: it goes, and so does
    // the offer. Only its manifest is read, which is quick, and its maker was checked when it arrived.
    val code = context.packageManager.getPackageArchiveInfo(file.path, 0)?.longVersionCode ?: 0L
    if (refusal(context.packageName, code, context.packageName, BuildConfig.VERSION_CODE.toLong(), emptySet(), emptySet()) != null) {
      file.delete()
      found.update { if (it?.release?.build == update.release.build) null else it }
      return
    }
    val intent = Intent(Intent.ACTION_VIEW).setDataAndType(FileProvider.getUriForFile(context, "${context.packageName}.files", file), TYPE).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
    // Other apps open these files too. Only Android's own can install one.
    val packages = context.packageManager
    packages.queryIntentActivities(intent, PackageManager.MATCH_SYSTEM_ONLY).map { it.activityInfo.packageName }
      .firstOrNull { packages.checkPermission(Manifest.permission.INSTALL_PACKAGES, it) == PackageManager.PERMISSION_GRANTED }?.let(intent::setPackage)
    if (!Folders.start(context, intent)) show(update.release, UpdateStep.Failed(R.string.update_not_allowed))
  }

  private fun folder(context: Context) = File(context.cacheDir, "update").apply { mkdirs() }

  private fun file(context: Context, release: Release) = File(folder(context), "${release.build}.apk")

  /** Leaves nothing behind of the versions before this one. Up to 0.21.001, files were called "Swirl-0.21.apk". */
  private fun tidy(context: Context, oldest: Int) = folder(context).listFiles().orEmpty().forEach { file ->
    val build = Regex("(?:Swirl-0\\.)?(\\d+)\\.(?:apk|part)").matchEntire(file.name)?.groupValues?.get(1)?.toIntOrNull()
    if (build == null || build < oldest) file.delete()
  }
}
