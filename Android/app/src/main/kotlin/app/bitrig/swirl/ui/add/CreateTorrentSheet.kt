package app.bitrig.swirl.ui.add

import android.content.Context
import android.net.Uri
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import android.util.Base64
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.LinearWavyProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.EngineException
import app.bitrig.swirl.engine.InspectedTorrent
import app.bitrig.swirl.feel.Haptic
import app.bitrig.swirl.store.Problem
import app.bitrig.swirl.store.SaveLocation
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AddOptions
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.parts.Card
import app.bitrig.swirl.ui.parts.ChoiceRow
import app.bitrig.swirl.ui.parts.FilledTonalButton
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.OutlinedTextField
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.parts.SectionTitle
import app.bitrig.swirl.ui.parts.Sheet
import app.bitrig.swirl.ui.parts.SwitchRow
import app.bitrig.swirl.ui.parts.paper
import app.bitrig.swirl.ui.settings.phoneOwnWords
import app.bitrig.swirl.ui.theme.isMaterial
import app.bitrig.swirl.ui.transfers.IconAndText
import java.io.File
import kotlin.coroutines.coroutineContext
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** Something picked to share: its address, name, and everything in it if it's a folder. */
private data class Source(val uri: Uri, val name: String, val isFolder: Boolean, val path: File?)

/**
 * Makes a torrent of files on this phone. That's always done by this phone's own engine, which seeds it here too: a server that's shown
 * doesn't have the files.
 */
@Composable
fun CreateTorrentSheet(app: AppModel, close: () -> Unit) {
  val context = LocalContext.current
  val scope = rememberCoroutineScope()
  var source by remember { mutableStateOf<Source?>(null) }
  var format by rememberSaveable { mutableStateOf("hybrid") }
  var pieceLength by rememberSaveable { mutableIntStateOf(0) }
  var trackers by rememberSaveable { mutableStateOf("") }
  // Web servers with the same files (BEP 19), one per line.
  var webSeeds by rememberSaveable { mutableStateOf("") }
  var comment by rememberSaveable { mutableStateOf("") }
  var isPrivate by rememberSaveable { mutableStateOf(false) }
  var seeds by rememberSaveable { mutableStateOf(true) }
  /** What it's doing now, and how far it is with that if it's known. */
  var step by remember { mutableStateOf<Pair<Int, Float?>?>(null) }
  var work by remember { mutableStateOf<Job?>(null) }

  val pickFile = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri -> if (uri != null) source = Source(uri, fileName(context, uri), false, null) }
  val pickFolder = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocumentTree()) { uri ->
    if (uri != null) source = Folders.path(uri).let { path -> Source(uri, path?.name ?: uri.lastPathSegment.orEmpty().substringAfterLast('/').substringAfterLast(':'), true, path) }
  }

  fun create() {
    val chosen = source ?: return
    work = scope.launch {
      try {
        // The engine needs a path it can read now and while seeding. What other apps saved has none, so that's copied.
        val own = chosen.path?.takeIf { path -> withContext(Dispatchers.IO) { isReadable(path) } }
        val content = own ?: run {
          step = R.string.copying to null
          withContext(Dispatchers.IO) { copy(context, chosen, File(app.swirl.ownSettings().downloadFolderPath.ifEmpty { Folders.usual(context).path })) { step = R.string.copying to it } }
        }
        app.swirl.creating.value = 0f
        step = R.string.hashing to null
        val output = File(content.parentFile, content.name + ".torrent")
        val tiers = trackers.split(Regex("\\n\\s*\\n")).map { tier -> tier.lines().map(String::trim).filter(String::isNotEmpty) }.filter { it.isNotEmpty() }
        app.swirl.callHere(
          "torrent.create", "path" to content.path, "format" to format, "pieceLength" to (pieceLength * 1024).takeIf { it > 0 }, "trackers" to tiers,
          "webSeeds" to webSeeds.lines().map(String::trim).filter(String::isNotEmpty),
          "comment" to comment.ifBlank { null }, "isPrivate" to isPrivate, "output" to output.path)
        if (seeds && output.exists()) {
          val data = withContext(Dispatchers.IO) { Base64.encodeToString(output.readBytes(), Base64.NO_WRAP) }
          val torrent = app.swirl.callHere(InspectedTorrent.serializer(), "torrent.inspect", "base64" to data)
          // Its files are where they are: a category's place mustn't move it elsewhere.
          app.add(torrent, AddOptions(SaveLocation.Folder(content.parent!!), placeIsChosen = true), isHere = true)
        }
        if (output.exists()) Folders.share(context, listOf(output))
        app.felt.tryEmit(Haptic.Success)
        app.news.tryEmit(app.localized.getString(R.string.torrent_created, output.name))
        close()
      } catch (e: CancellationException) {
        throw e
      } catch (e: Exception) {
        app.swirl.stores.report(Problem(R.string.couldnt_create_torrent, e.localizedMessage ?: e.toString(), (e as? EngineException)?.title))
      }
      step = null
    }
  }

  Sheet(
    stringResource(R.string.create_torrent),
    {
      work?.cancel()
      close()
    },
    bottom = {
      val isMaterial = isMaterial
      val now = step
      if (now != null) Column(if (isMaterial) Modifier else Modifier.fillMaxWidth().paper().padding(20.dp), Arrangement.spacedBy(8.dp)) { Work(app, now.first, now.second) }
      // Without Material You, what's going on is in the button's place.
      if (isMaterial || now == null) MainButton(stringResource(R.string.create), R.drawable.ic_upload, source != null && now == null, R.drawable.ic_wand, act = ::create)
    },
  ) {
    // While a server is shown, it isn't in the list behind this afterwards.
    phoneOwnWords(app)?.let { Note(it) }
    if (!isMaterial) {
      Group(title = stringResource(R.string.content), footer = stringResource(R.string.copy_note)) {
        source?.let { chosen -> row { Row(chosen.name, icon = if (chosen.isFolder) R.drawable.ic_folder else R.drawable.ic_file) } }
        row { ActRow(stringResource(R.string.choose_file), R.drawable.ic_line_file) { pickFile.launch(arrayOf("*/*")) } }
        row { ActRow(stringResource(R.string.choose_folder), R.drawable.ic_line_folder) { pickFolder.launch(null) } }
      }
      FormatGroup(format, pieceLength, { format = it }) { pieceLength = it }
      Column {
        SectionTitle(stringResource(R.string.trackers))
        Card {
          PlainField(
            trackers, { trackers = it }, stringResource(R.string.trackers), Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 14.dp), "udp://tracker.example.org:1337/announce", style = codeStyle, lines = 3..6,
            keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, keyboardType = KeyboardType.Uri))
        }
        Footer(stringResource(R.string.trackers_note), Modifier.padding(top = 8.dp))
      }
      Column {
        SectionTitle(stringResource(R.string.web_seeds))
        Card {
          PlainField(
            webSeeds, { webSeeds = it }, stringResource(R.string.web_seeds), Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 14.dp), "https://example.org/files/", style = codeStyle,
            lines = 2..4, keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, keyboardType = KeyboardType.Uri))
        }
        Footer(stringResource(R.string.web_seeds_note), Modifier.padding(top = 8.dp))
      }
      Group(footer = stringResource(R.string.private_note)) {
        row {
          val name = stringResource(R.string.comment)
          PlainField(comment, { comment = it }, name, Modifier.fillMaxWidth().heightIn(min = 54.dp).padding(horizontal = 20.dp, vertical = 8.dp), name)
        }
        row { SwitchRow(stringResource(R.string.private_torrent), isPrivate) { isPrivate = it } }
        row { SwitchRow(stringResource(R.string.start_seeding), seeds) { seeds = it } }
      }
      return@Sheet
    }
    Group(footer = stringResource(R.string.copy_note)) {
      row { Row(stringResource(R.string.content), detail = source?.name ?: stringResource(R.string.nothing_chosen), icon = if (source?.isFolder == true) R.drawable.ic_folder else R.drawable.ic_file) }
    }
    Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
      FilledTonalButton({ pickFile.launch(arrayOf("*/*")) }, Modifier.weight(1f)) { IconAndText(R.drawable.ic_file, stringResource(R.string.choose_file)) }
      FilledTonalButton({ pickFolder.launch(null) }, Modifier.weight(1f)) { IconAndText(R.drawable.ic_folder, stringResource(R.string.choose_folder)) }
    }
    FormatGroup(format, pieceLength, { format = it }) { pieceLength = it }
    OutlinedTextField(
      trackers, { trackers = it }, Modifier.fillMaxWidth(), label = { Text(stringResource(R.string.trackers)) }, placeholder = { Text("udp://tracker.example.org:1337/announce", maxLines = 1) },
      supportingText = { Text(stringResource(R.string.trackers_note)) }, minLines = 3, maxLines = 6, shape = MaterialTheme.shapes.large,
      textStyle = MaterialTheme.typography.bodyMedium.copy(fontFamily = FontFamily.Monospace))
    OutlinedTextField(
      webSeeds, { webSeeds = it }, Modifier.fillMaxWidth(), label = { Text(stringResource(R.string.web_seeds)) }, placeholder = { Text("https://example.org/files/", maxLines = 1) },
      supportingText = { Text(stringResource(R.string.web_seeds_note)) }, minLines = 2, maxLines = 4, shape = MaterialTheme.shapes.large,
      textStyle = MaterialTheme.typography.bodyMedium.copy(fontFamily = FontFamily.Monospace))
    OutlinedTextField(comment, { comment = it }, Modifier.fillMaxWidth(), label = { Text(stringResource(R.string.comment)) }, shape = MaterialTheme.shapes.large)
    Group {
      row { SwitchRow(stringResource(R.string.private_torrent), isPrivate, stringResource(R.string.private_note)) { isPrivate = it } }
      row { SwitchRow(stringResource(R.string.start_seeding), seeds) { seeds = it } }
    }
  }
}

@Composable
private fun FormatGroup(format: String, pieceLength: Int, setFormat: (String) -> Unit, setPieceLength: (Int) -> Unit) = Group(footer = stringResource(R.string.hybrid_note)) {
  row {
    ChoiceRow(
      stringResource(R.string.format), listOf("hybrid", "v1", "v2"), format, { stringResource(if (it == "hybrid") R.string.format_hybrid else if (it == "v1") R.string.format_v1 else R.string.format_v2) }, choose = setFormat)
  }
  row {
    ChoiceRow(
      stringResource(R.string.piece_size), listOf(0, 16, 32, 64, 128, 256, 512, 1024, 2048, 4096, 8192, 16384), pieceLength, { if (it == 0) stringResource(R.string.automatic) else Format.bytes(it * 1024L) },
      choose = setPieceLength)
  }
}

/** What it's doing, and how far it is with that. */
@Composable
private fun Work(app: AppModel, text: Int, progress: Float?) {
  Text(stringResource(text), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
  val hashed by app.swirl.creating.collectAsStateWithLifecycle()
  if (text == R.string.hashing) LinearWavyProgressIndicator({ hashed }, Modifier.fillMaxWidth())
  else if (progress == null) LinearWavyProgressIndicator(Modifier.fillMaxWidth()) else LinearWavyProgressIndicator({ progress }, Modifier.fillMaxWidth())
}

/** Whether everything in it can be opened by its path, and not only listed. */
private fun isReadable(path: File): Boolean = path.exists() && path.walk().filter { it.isFile }.take(200).all { file -> runCatching { file.inputStream().use { it.read() } }.isSuccess } &&
  (path.isFile || path.listFiles()?.isNotEmpty() == true)

private fun fileName(context: Context, uri: Uri): String =
  context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { if (it.moveToFirst()) it.getString(0) else null } ?: uri.lastPathSegment.orEmpty()

/** Copies a picked file, or a folder with everything in it. */
private suspend fun copy(context: Context, source: Source, folder: File, progress: (Float) -> Unit): File {
  val files = if (source.isFolder) list(context, source.uri, DocumentsContract.getTreeDocumentId(source.uri), source.name) else listOf(Triple(source.uri, source.name, size(context, source.uri)))
  val total = files.sumOf { it.third }.coerceAtLeast(1)
  var done = 0L
  val top = generateSequence(1) { it + 1 }.map { File(folder, if (it == 1) source.name else numbered(source.name, it)) }.first { !it.exists() }
  for ((uri, path, size) in files) {
    if (!coroutineContext.isActive) throw CancellationException()
    Folders.copy(context, uri, if (source.isFolder) File(top, path.substringAfter('/')) else top) { progress(((done + it).toFloat() / total).coerceAtMost(1f)) }
    done += size
  }
  return top
}

private fun numbered(name: String, number: Int): String {
  val dot = name.lastIndexOf('.')
  return if (dot > 0) "${name.take(dot)} $number${name.drop(dot)}" else "$name $number"
}

private fun size(context: Context, uri: Uri): Long =
  context.contentResolver.query(uri, arrayOf(OpenableColumns.SIZE), null, null, null)?.use { if (it.moveToFirst()) it.getLong(0) else null } ?: 0

private fun list(context: Context, tree: Uri, id: String, path: String): List<Triple<Uri, String, Long>> {
  val columns = arrayOf(DocumentsContract.Document.COLUMN_DOCUMENT_ID, DocumentsContract.Document.COLUMN_DISPLAY_NAME, DocumentsContract.Document.COLUMN_MIME_TYPE, DocumentsContract.Document.COLUMN_SIZE)
  val found = mutableListOf<Triple<Uri, String, Long>>()
  context.contentResolver.query(DocumentsContract.buildChildDocumentsUriUsingTree(tree, id), columns, null, null, null)?.use { cursor ->
    while (cursor.moveToNext()) {
      val child = cursor.getString(0)
      val name = "$path/${cursor.getString(1)}"
      if (cursor.getString(2) == DocumentsContract.Document.MIME_TYPE_DIR) found += list(context, tree, child, name)
      else found += Triple(DocumentsContract.buildDocumentUriUsingTree(tree, child), name, cursor.getLong(3))
    }
  }
  return found
}
