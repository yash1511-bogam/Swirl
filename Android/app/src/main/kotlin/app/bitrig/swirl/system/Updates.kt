package app.bitrig.swirl.system

import android.content.Context
import android.content.Intent
import androidx.core.net.toUri
import app.bitrig.swirl.BuildConfig
import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.store.Prefs
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.ListSerializer
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL

/** A newer version, and where to get it. */
data class Release(val version: String, val build: Int, val download: String)

/** Finds Swirl's newest version for Android on GitHub. Android itself asks before anything is installed. */
object Updates {
  private const val PAUSE = 6 * 60 * 60 * 1000L
  private val found = MutableStateFlow<Release?>(null)
  val available: StateFlow<Release?> = found

  @Serializable
  private data class Asset(val name: String = "", val browser_download_url: String = "")

  @Serializable
  private data class Entry(val tag_name: String = "", val draft: Boolean = false, val prerelease: Boolean = false, val assets: List<Asset> = emptyList())

  /** Looks if it hasn't for a while. */
  suspend fun checkSometimes(prefs: Prefs) {
    if (prefs.values.checksForUpdates && System.currentTimeMillis() - prefs.values.lastUpdateCheck > PAUSE) check(prefs)
  }

  suspend fun check(prefs: Prefs): Result<Release?> = withContext(Dispatchers.IO) {
    runCatching {
      val newest = newest(fetch()).takeIf { it != null && it.build > BuildConfig.VERSION_CODE }
      prefs.update { copy(lastUpdateCheck = System.currentTimeMillis()) }
      found.value = newest
      newest
    }
  }

  private fun fetch(): String {
    val connection = URL("https://api.github.com/repos/${BuildConfig.UPDATE_REPOSITORY}/releases?per_page=20").openConnection() as HttpURLConnection
    connection.connectTimeout = 15_000
    connection.readTimeout = 15_000
    connection.setRequestProperty("Accept", "application/vnd.github+json")
    try {
      if (connection.responseCode != 200) throw IOException("HTTP ${connection.responseCode}")
      return connection.inputStream.bufferedReader().readText()
    } finally {
      connection.disconnect()
    }
  }

  /** Only releases with an app for Android count: some are for the Mac alone. */
  internal fun newest(json: String): Release? =
    EngineClient.json.decodeFromString(ListSerializer(Entry.serializer()), json).filter { !it.draft && !it.prerelease }.mapNotNull { entry ->
      val file = entry.assets.firstOrNull { it.name.endsWith(".apk") } ?: return@mapNotNull null
      val build = Regex("v?0\\.(\\d+)").matchEntire(entry.tag_name)?.groupValues?.get(1)?.toIntOrNull() ?: return@mapNotNull null
      Release("0.$build", build, file.browser_download_url)
    }.maxByOrNull { it.build }

  /** The browser downloads it, and opening it there installs it. */
  fun open(context: Context, release: Release) { Folders.start(context, Intent(Intent.ACTION_VIEW, release.download.toUri())) }
}
