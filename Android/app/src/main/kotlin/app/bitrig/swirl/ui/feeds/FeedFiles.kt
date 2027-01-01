package app.bitrig.swirl.ui.feeds

import android.content.Context
import android.net.Uri
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.annotation.StringRes
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.EngineException
import app.bitrig.swirl.engine.FeedImportResult
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.store.Problem
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.parts.AlertDialog
import app.bitrig.swirl.ui.parts.TextButton
import java.io.File
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** Moving feeds (OPML) and rules in and out: from and to a file the person picks, or through the share sheet. */
class FeedFiles internal constructor(
  val importRules: () -> Unit,
  val importFeeds: () -> Unit,
  /** All rules, or these. */
  val saveRules: (ids: List<String>?, name: String?) -> Unit,
  val shareRules: (ids: List<String>?, name: String?) -> Unit,
  val saveFeeds: () -> Unit,
  val shareFeeds: () -> Unit,
)

/** The engine reads at most this much of a file that's moved in, and says so for a larger one. A copy stops just past it. */
private const val LARGEST_IMPORT = (8L shl 20) + 1

private enum class Kind(val method: String, @param:StringRes val done: Int, @param:StringRes val failed: Int, @param:StringRes val notSaved: Int, val ending: String, val type: String) {
  Rules("feed.rule.import", R.string.feedrule_imported, R.string.feedrule_couldnt_import, R.string.feedrule_couldnt_export, "json", "application/json"),
  Feeds("feed.opml.import", R.string.feeds_imported, R.string.feeds_couldnt_import, R.string.feeds_couldnt_export, "opml", "text/x-opml"),
}

@Composable
fun rememberFeedFiles(app: AppModel): FeedFiles {
  val context = LocalContext.current
  val scope = rememberCoroutineScope()
  val haptics = LocalHaptics.current
  val store = app.swirl.feedRules
  val ruleFile = stringResource(R.string.feedrule_file_name)
  var told by remember { mutableStateOf<Pair<Kind, FeedImportResult>?>(null) }
  // What's written once the person chose where.
  var pending by remember { mutableStateOf<Pair<Kind, String>?>(null) }
  // Kept when Android closes the app while its picker is open, so that what comes back is read as what was asked for.
  var importing by rememberSaveable { mutableStateOf(Kind.Rules) }

  fun fail(kind: Kind, saving: Boolean, e: Exception) {
    haptics.failure()
    app.swirl.stores.report(Problem(if (saving) kind.notSaved else kind.failed, e.localizedMessage ?: e.toString(), (e as? EngineException)?.title))
  }

  val open = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri: Uri? ->
    val kind = importing
    if (uri != null) scope.launch {
      try {
        val file = copyForImport(context, uri)
        val result = try {
          // A server can't open a file of this phone by its path, and takes only folders of its own: it gets what's in the file.
          val what = if (app.swirl.remote.chosen.value == null) "path" to file.path else "text" to withContext(Dispatchers.IO) { file.readText() }
          app.swirl.stores.client.call(FeedImportResult.serializer(), kind.method, what)
        } finally {
          file.delete()
        }
        haptics.success()
        told = kind to result
      } catch (e: CancellationException) {
        throw e
      } catch (e: Exception) {
        fail(kind, false, e)
      }
    }
  }
  fun created(uri: Uri?) {
    val (kind, text) = pending ?: return
    pending = null
    if (uri != null) scope.launch {
      try {
        withContext(Dispatchers.IO) {
          context.contentResolver.openOutputStream(uri, "wt")?.use { it.write(text.toByteArray()) } ?: throw java.io.FileNotFoundException(uri.toString())
        }
        haptics.success()
      } catch (e: CancellationException) {
        throw e
      } catch (e: Exception) {
        fail(kind, true, e)
      }
    }
  }
  val createRules = rememberLauncherForActivityResult(ActivityResultContracts.CreateDocument(Kind.Rules.type), ::created)
  val createFeeds = rememberLauncherForActivityResult(ActivityResultContracts.CreateDocument(Kind.Feeds.type), ::created)

  /** Asks the engine for the file's text, and then hands it on. */
  fun export(kind: Kind, read: suspend () -> String, use: suspend (String) -> Unit) = scope.launch {
    try {
      use(read())
    } catch (e: CancellationException) {
      throw e
    } catch (e: Exception) {
      fail(kind, true, e)
    }
  }
  fun share(kind: Kind, name: String, text: String) = scope.launch {
    try {
      val file = withContext(Dispatchers.IO) {
        // A folder that only the share sheet can reach (res/xml/files.xml), where the same name is written over.
        val folder = File(context.cacheDir, "exports").apply { mkdirs() }
        File(folder, "$name.${kind.ending}").apply { writeText(text) }
      }
      if (!Folders.share(context, listOf(file))) haptics.failure()
    } catch (e: CancellationException) {
      throw e
    } catch (e: Exception) {
      fail(kind, true, e)
    }
  }

  told?.let { (kind, result) ->
    AlertDialog(
      { told = null }, { TextButton({ told = null }) { Text(stringResource(R.string.ok)) } },
      title = { Text(stringResource(kind.done)) }, text = { Text(importWords(result)) })
  }

  return remember(store, ruleFile) {
    FeedFiles(
      importRules = {
        // A file of rules can name folders, which a server only takes from its own screens (Rights.swift).
        val server = app.swirl.remote.chosenServer
        if (server != null && "feed.rule.import" !in server.methods) {
          fail(Kind.Rules, false, EngineException(null, app.localized.getString(R.string.remote_not_here, server.name), "notOnServer"))
        } else {
          importing = Kind.Rules
          open.launch(arrayOf("*/*"))
        }
      },
      importFeeds = {
        importing = Kind.Feeds
        open.launch(arrayOf("*/*"))
      },
      saveRules = { ids, name ->
        export(Kind.Rules, { store.exportRules(ids) }) {
          pending = Kind.Rules to it
          createRules.launch(fileName(name.orEmpty(), ruleFile) + ".json")
        }
      },
      shareRules = { ids, name -> export(Kind.Rules, { store.exportRules(ids) }) { share(Kind.Rules, fileName(name.orEmpty(), ruleFile), it) } },
      saveFeeds = {
        export(Kind.Feeds, { store.exportFeeds() }) {
          pending = Kind.Feeds to it
          createFeeds.launch("$FEEDS_FILE.opml")
        }
      },
      shareFeeds = { export(Kind.Feeds, { store.exportFeeds() }) { share(Kind.Feeds, FEEDS_FILE, it) } },
    )
  }
}

/** What OPML files of Swirl are called on every device (`OPML.defaultTitle`). */
private const val FEEDS_FILE = "Swirl Feeds"

/** What was moved in, line by line, as the Mac app says it. */
@Composable
private fun importWords(result: FeedImportResult): String = listOfNotNull(
  stringResource(R.string.feedrule_new_rules, result.rules).takeIf { result.rules > 0 },
  stringResource(R.string.feeds_new_feeds, result.feeds),
  stringResource(R.string.feeds_left_out, result.skipped).takeIf { result.skipped > 0 },
).joinToString("\n")

/** A copy in the cache that the engine can open by its path, a byte longer than it reads at most, so that it notices a larger file. */
private suspend fun copyForImport(context: Context, uri: Uri): File = withContext(Dispatchers.IO) {
  val folder = File(context.cacheDir, "engine/imports").apply { mkdirs() }
  val file = File(folder, UUID.randomUUID().toString())
  val input = context.contentResolver.openInputStream(uri) ?: throw java.io.FileNotFoundException(uri.toString())
  input.use { from ->
    file.outputStream().use { to ->
      val buffer = ByteArray(64 * 1024)
      var total = 0L
      while (total < LARGEST_IMPORT) {
        val count = from.read(buffer, 0, minOf(buffer.size.toLong(), LARGEST_IMPORT - total).toInt())
        if (count < 0) break
        to.write(buffer, 0, count)
        total += count
      }
    }
  }
  file
}
