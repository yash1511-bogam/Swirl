package app.bitrig.swirl.ui.settings

import android.content.Context
import android.net.Uri
import android.provider.OpenableColumns
import android.text.format.DateUtils
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.AddressBan
import app.bitrig.swirl.engine.BanList
import app.bitrig.swirl.engine.BlocklistListState
import app.bitrig.swirl.engine.BlocklistSettings
import app.bitrig.swirl.engine.BlocklistSource
import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.engine.remote.RemoteRight
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.parts.ActionIcon
import app.bitrig.swirl.ui.parts.AlertDialog
import app.bitrig.swirl.ui.parts.ChoiceRow
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.OutlinedTextField
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.parts.SwitchRow
import app.bitrig.swirl.ui.parts.TextButton
import app.bitrig.swirl.ui.parts.Toggle
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.remote.rememberServerPathPicker
import app.bitrig.swirl.ui.remote.serverPathName
import app.bitrig.swirl.ui.remote.shownRight
import app.bitrig.swirl.ui.theme.LocalStatusColors
import java.io.File
import java.util.UUID
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** Blocklists and lasting bans on the Privacy page: the lists and how they load, servers, the rules for clients that only take, and the bans to see and lift. */
fun LazyListScope.blocklistSettings(app: AppModel) {
  item { BlocklistGroups(app) }
}

/** What's copied of a picked file at most: the engine refuses anything larger than 64 MB and says so. */
private const val LARGEST_COPY = (64L shl 20) + 1

/** Bans shown at once. The rest are lifted with "Lift all". */
private const val SHOWN_BANS = 100

@Composable
private fun BlocklistGroups(app: AppModel) {
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val shown by app.transfers.state.collectAsStateWithLifecycle()
  // The lists and bans of the device that's shown, with its numbers: a server's are changed with the right to manage it, loaded again and
  // banned with the right to control it.
  val status = shown.statistics.blocklist
  val isServer = isServerShown(app)
  val mayChange = mayChangeSettings(app)
  val mayControl = shownRight(app) >= RemoteRight.control
  val options = settings.blocklists
  val context = LocalContext.current
  var addsList by rememberSaveable { mutableStateOf(false) }
  var showsBans by rememberSaveable { mutableStateOf(false) }
  var bans by remember { mutableStateOf(emptyList<AddressBan>()) }
  fun set(new: BlocklistSettings) = app.settings.set("blocklists" to EngineClient.json.encodeToJsonElement(BlocklistSettings.serializer(), new))
  fun ask(method: String, vararg arguments: Pair<String, Any?>) = app.swirl.stores.perform { call(method, *arguments) }
  val pick = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
    if (uri != null) app.swirl.stores.perform(R.string.couldnt_import_blocklist) {
      val (file, name) = copyForImport(context, uri)
      call("blocklist.import", "path" to file.path, "name" to name)
    }
  }
  // A server's file is on the server, in a folder it lets this device name.
  val pickThere = rememberServerPathPicker(app, isFile = true) { path ->
    app.swirl.stores.perform(R.string.couldnt_import_blocklist) { call("blocklist.import", "path" to path, "name" to serverPathName(path).substringBeforeLast('.')) }
  }
  // Asked again whenever a ban comes, goes or ends, while the list is open.
  LaunchedEffect(showsBans, status.bansRevision, status.bans, isServer) {
    if (showsBans) bans = runCatching { app.swirl.stores.client.call(BanList.serializer(), "ban.list").bans }.getOrDefault(bans)
  }
  val canAdd = options.lists.size < BlocklistSettings.LARGEST && mayChange

  ServerSettings(app) { Column(Modifier.fillMaxWidth(), Arrangement.spacedBy(16.dp), Alignment.CenterHorizontally) {
    Group(Modifier.readable(), stringResource(R.string.blocklists), stringResource(R.string.blocklists_note)) {
      options.lists.forEach { source -> row { ListRow(app, source, status.list(source.id), mayChange) } }
      if (status.isPreparing) row { Row(stringResource(R.string.getting_lists_ready), icon = R.drawable.ic_sync) }
      if (status.ipv4Ranges + status.ipv6Ranges > 0) row { Row(stringResource(R.string.ranges_kept_away, status.ipv4Ranges + status.ipv6Ranges), icon = R.drawable.ic_shield) }
      row {
        Row(stringResource(R.string.add_from_web), Modifier.clickable(canAdd, role = Role.Button) { addsList = true }, icon = R.drawable.ic_add_link, isEnabled = canAdd)
      }
      row {
        Row(
          stringResource(R.string.import_file), Modifier.clickable(canAdd, role = Role.Button) { if (isServer) pickThere(null) else pick.launch(arrayOf("*/*")) },
          icon = R.drawable.ic_note_add, isEnabled = canAdd)
      }
      if (options.lists.any { !it.isImported }) {
        row { ChoiceRow(stringResource(R.string.load_again), BlocklistSettings.intervals, options.updateHours, { intervalName(it) }) { set(options.copy(updateHours = it)) } }
        row {
          val isLoading = status.lists.any { it.isUpdating }
          Row(stringResource(R.string.load_now), detail = stringResource(R.string.waits_for_wifi).takeIf { status.waitsForWiFi }, isEnabled = !isLoading && mayControl) {
            ActionIcon(R.drawable.ic_refresh, stringResource(R.string.load_now), isEnabled = !isLoading && mayControl) { ask("blocklist.update") }
          }
        }
      }
      if (options.lists.isNotEmpty()) {
        row { SwitchRow(stringResource(R.string.also_trackers_web_seeds), options.appliesToServers) { set(options.copy(appliesToServers = it)) } }
      }
    }
    Group(Modifier.readable(), stringResource(R.string.bans), stringResource(R.string.bans_note)) {
      row { SwitchRow(stringResource(R.string.ban_takers), options.bansTakers) { set(options.copy(bansTakers = it)) } }
      row {
        Row(stringResource(R.string.banned_now, status.bans), Modifier.clickable(role = Role.Button) { showsBans = !showsBans }) {
          Icon(painterResource(if (showsBans) R.drawable.ic_expand_less else R.drawable.ic_expand_more), null, tint = MaterialTheme.colorScheme.outline)
        }
      }
      if (showsBans) {
        bans.take(SHOWN_BANS).forEach { ban -> row { BanRow(ban, mayChange) { ask("ban.lift", "host" to ban.address) } } }
        if (bans.isNotEmpty()) {
          row {
            Row(stringResource(R.string.lift_all), Modifier.clickable(mayChange, role = Role.Button) { ask("ban.liftAll") }, icon = R.drawable.ic_lock_open, isEnabled = mayChange)
          }
        }
      }
    }
  } }
  if (addsList) AddListDialog({ addsList = false }) { url, name ->
    addsList = false
    ask("blocklist.add", "url" to url, "name" to name)
  }
}

/** One list: on or off, how many entries it has and from when, or why it didn't load; and a way to remove it. */
@Composable
private fun ListRow(app: AppModel, source: BlocklistSource, state: BlocklistListState?, mayChange: Boolean) {
  val colors = LocalStatusColors.current
  val remove = stringResource(R.string.remove)
  fun ask(method: String, vararg arguments: Pair<String, Any?>) = app.swirl.stores.perform { call(method, *arguments) }
  val entries = state?.entries
  val problem = state?.problem
  val updated = state?.updated
  val parts = when {
    state?.isUpdating == true -> listOf(stringResource(R.string.loading_list))
    entries != null -> listOfNotNull(
      stringResource(R.string.entries_count, entries), updated?.let { relative(it) },
      problem?.let { stringResource(R.string.couldnt_load_again, it) })
    problem != null -> listOf(problem)
    !source.isEnabled -> listOf(stringResource(R.string.off))
    else -> listOf(stringResource(R.string.not_loaded_yet))
  }
  val detail = (parts + listOfNotNull(source.url)).joinToString("\n")
  Row(
    source.name.ifBlank { source.url.orEmpty() },
    Modifier.toggleable(source.isEnabled, enabled = mayChange, role = Role.Switch) { ask("blocklist.setEnabled", "id" to source.id, "on" to it) }
      .semantics { if (mayChange) customActions = listOf(CustomAccessibilityAction(remove) { ask("blocklist.remove", "id" to source.id); true }) },
    detail = detail, detailColor = if (problem != null) colors.warning else MaterialTheme.colorScheme.onSurfaceVariant,
  ) {
    ActionIcon(R.drawable.ic_delete, remove, isEnabled = mayChange) { ask("blocklist.remove", "id" to source.id) }
    Toggle(source.isEnabled, null)
  }
}

/** One ban: the address, why and where, until when, and "Lift". */
@Composable
private fun BanRow(ban: AddressBan, mayLift: Boolean, lift: () -> Unit) {
  val ends = ban.ends?.let { stringResource(R.string.ends_at, relative(it)) } ?: stringResource(R.string.until_lifted)
  Row(ban.address, detail = listOfNotNull(ban.reasonText.ifBlank { null }, ban.context, ends).joinToString(" · ")) {
    ActionIcon(R.drawable.ic_lock_open, stringResource(R.string.lift), isEnabled = mayLift, act = lift)
  }
}

/** A list from the web: its address, and a name if the person wants one. */
@Composable
private fun AddListDialog(dismiss: () -> Unit, add: (String, String) -> Unit) {
  var address by rememberSaveable { mutableStateOf("") }
  var name by rememberSaveable { mutableStateOf("") }
  val isValid = address.trim().let { (it.startsWith("https://", true) || it.startsWith("http://", true)) && it.length > 10 && ' ' !in it }
  AlertDialog(
    dismiss, { TextButton({ add(address.trim(), name.trim()) }, enabled = isValid) { Text(stringResource(R.string.add)) } },
    dismissButton = { TextButton(dismiss) { Text(stringResource(R.string.cancel)) } },
    title = { Text(stringResource(R.string.add_blocklist)) },
    text = {
      Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Text(stringResource(R.string.blocklist_forms))
        OutlinedTextField(
          address, { address = it }, label = { Text(stringResource(R.string.address)) }, placeholder = { Text("https://example.com/level1.gz", maxLines = 1) },
          singleLine = true, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri))
        OutlinedTextField(name, { name = it }, label = { Text(stringResource(R.string.name)) }, singleLine = true)
      }
    })
}

@Composable
private fun intervalName(hours: Int) = when (hours) {
  0 -> stringResource(R.string.only_by_hand)
  24 -> stringResource(R.string.every_day)
  72 -> stringResource(R.string.every_3_days)
  168 -> stringResource(R.string.every_week)
  else -> pluralStringResource(R.plurals.every_hours, hours, hours)
}

/** "2 hours ago", in the person's language. */
private fun relative(seconds: Double): String =
  DateUtils.getRelativeTimeSpanString((seconds * 1000).toLong(), System.currentTimeMillis(), DateUtils.MINUTE_IN_MILLIS).toString()

/** A copy of what the person picked in the engine's cache, which it takes from there, with the file's name without its ending. */
private suspend fun copyForImport(context: Context, uri: Uri): Pair<File, String> = withContext(Dispatchers.IO) {
  val resolver = context.contentResolver
  val shown = resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { if (it.moveToFirst()) it.getString(0) else null }
  val folder = File(context.cacheDir, "engine/blocklists").apply { mkdirs() }
  val file = File(folder, UUID.randomUUID().toString())
  val input = resolver.openInputStream(uri) ?: throw java.io.FileNotFoundException(shown ?: uri.toString())
  input.use { from ->
    file.outputStream().use { to ->
      val buffer = ByteArray(64 * 1024)
      var total = 0L
      while (total < LARGEST_COPY) {
        val count = from.read(buffer, 0, minOf(buffer.size.toLong(), LARGEST_COPY - total).toInt())
        if (count < 0) break
        to.write(buffer, 0, count)
        total += count
      }
    }
  }
  file to (shown?.substringBeforeLast('.')?.ifBlank { null } ?: shown.orEmpty())
}
