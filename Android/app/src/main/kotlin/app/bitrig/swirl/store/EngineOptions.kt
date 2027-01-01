package app.bitrig.swirl.store

import android.content.Context
import android.util.Base64
import app.bitrig.swirl.BuildConfig
import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.system.Languages
import kotlinx.serialization.json.JsonObject
import java.io.File
import java.security.KeyStore
import java.util.TimeZone

/** What the engine has to know before it starts. */
object EngineOptions {
  fun make(context: Context): JsonObject {
    val data = File(context.filesDir, "engine").apply { mkdirs() }
    val cache = File(context.cacheDir, "engine").apply { mkdirs() }
    val language = Languages.current(context)
    return EngineClient.json(
      "dataDir" to data.path, "cacheDir" to cache.path, "downloadDir" to Folders.usual(context).path, "caBundle" to certificates(context)?.path,
      "language" to language,
      "timeZone" to TimeZone.getDefault().id, "libraryDir" to context.applicationInfo.nativeLibraryDir, "strings" to strings(context, language),
      "deviceClass" to deviceClass(context),
      "connectionCheck" to BuildConfig.CONNECTION_CHECK.ifEmpty { null })
  }

  /** Tablets can spare more memory for what's on its way than phones. A foldable says what it is when the engine starts. */
  private fun deviceClass(context: Context) = if (context.resources.configuration.smallestScreenWidthDp >= 600) "tablet" else "phone"

  /** The certificates this device trusts, in the one file that the engine's connections can read. */
  private fun certificates(context: Context): File? {
    val file = File(context.filesDir, "certificates.pem")
    val week = 7 * 24 * 60 * 60 * 1000L
    if (file.exists() && System.currentTimeMillis() - file.lastModified() < week) return file
    return runCatching {
      val store = KeyStore.getInstance("AndroidCAStore").apply { load(null) }
      val new = File(context.filesDir, "certificates.tmp")
      new.bufferedWriter().use { out ->
        // Only the system's own: one that somebody added could read everything.
        for (alias in store.aliases().asSequence().filter { it.startsWith("system:") }) {
          out.write("-----BEGIN CERTIFICATE-----\n")
          out.write(Base64.encodeToString(store.getCertificate(alias).encoded, Base64.DEFAULT))
          out.write("-----END CERTIFICATE-----\n")
        }
      }
      new.renameTo(file)
      file
    }.getOrNull()
  }

  /** The engine's own words in the person's language. Android/tools/strings.py makes the files. */
  private fun strings(context: Context, language: String): JsonObject =
    runCatching { EngineClient.json.parseToJsonElement(context.assets.open("engine/$language.json").bufferedReader().readText()) as JsonObject }
      .getOrDefault(JsonObject(emptyMap()))
}
