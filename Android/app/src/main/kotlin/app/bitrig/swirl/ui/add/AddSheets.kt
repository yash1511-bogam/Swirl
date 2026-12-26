package app.bitrig.swirl.ui.add

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialShapes
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TriStateCheckbox
import androidx.compose.material3.toShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.state.ToggleableState
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.InspectedTorrent
import app.bitrig.swirl.engine.TransferPriority
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.store.Tab
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.system.Links
import app.bitrig.swirl.ui.AddOptions
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.detail.FileNode
import app.bitrig.swirl.ui.detail.rows
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.SectionTitle
import app.bitrig.swirl.ui.parts.Sheet
import app.bitrig.swirl.ui.parts.SwitchRow
import app.bitrig.swirl.ui.parts.card
import app.bitrig.swirl.ui.parts.fileIcon
import app.bitrig.swirl.ui.transfers.PriorityPicker
import app.bitrig.swirl.store.SaveLocation

/** The options that every new transfer has. */
@Composable
private fun ColumnScope.OptionRows(app: AppModel, options: AddOptions, change: (AddOptions) -> Unit) {
  Group {
    row { PlaceRow(app, options.place) { change(options.copy(place = it)) } }
    row { SwitchRow(stringResource(R.string.start_now), options.startNow, icon = R.drawable.ic_play) { change(options.copy(startNow = it)) } }
    row { SwitchRow(stringResource(R.string.sequential_option), options.sequential, icon = R.drawable.ic_queue) { change(options.copy(sequential = it)) } }
  }
  if (options.place is SaveLocation.Cloud) Note(stringResource(R.string.cloud_note))
  Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
    SectionTitle(stringResource(R.string.priority))
    PriorityPicker(options.priority) { change(options.copy(priority = it)) }
  }
  OutlinedTextField(
    options.labels.joinToString(", "), { change(options.copy(labels = it.split(","))) }, Modifier.fillMaxWidth(), label = { Text(stringResource(R.string.labels_optional)) },
    placeholder = { Text("Linux ISOs") }, singleLine = true, shape = MaterialTheme.shapes.large, leadingIcon = { Icon(painterResource(R.drawable.ic_label), null) })
}

private fun AddOptions.cleaned() = copy(labels = labels.map(String::trim).filter(String::isNotEmpty).distinct())

@Composable
fun MainButton(text: String, icon: Int, isEnabled: Boolean = true, act: () -> Unit) {
  val haptics = LocalHaptics.current
  Button(
    {
      haptics.success()
      act()
    }, ButtonDefaults.shapes(), Modifier.fillMaxWidth().heightIn(min = ButtonDefaults.MediumContainerHeight), isEnabled) {
    Icon(painterResource(icon), null, Modifier.size(24.dp))
    Text(text, Modifier.padding(start = 10.dp), style = MaterialTheme.typography.titleMedium)
  }
}

@Composable
fun AddMagnetSheet(app: AppModel, draft: String, close: () -> Unit) {
  val context = LocalContext.current
  var text by rememberSaveable { mutableStateOf(draft) }
  var options by remember { mutableStateOf(AddOptions(app.settings.downloadLocation, app.settings.values.startAutomatically)) }
  val links = text.lines().map(String::trim).filter(String::isNotEmpty)
  val isValid = links.isNotEmpty() && links.all(Links::isMagnet)
  Sheet(
    stringResource(R.string.add_magnet), close,
    bottom = {
      MainButton(stringResource(R.string.add), R.drawable.ic_add, isValid) {
        app.place(options.place) {
          app.addMagnets(links, options.cleaned().copy(place = it))
          close()
        }
      }
    },
  ) {
    OutlinedTextField(
      text, { text = it }, Modifier.fillMaxWidth(), label = { Text(stringResource(R.string.magnet_links)) }, placeholder = { Text("magnet:?xt=urn:btih:…") }, minLines = 3, maxLines = 6,
      textStyle = MaterialTheme.typography.bodyMedium.copy(fontFamily = FontFamily.Monospace), shape = MaterialTheme.shapes.large, isError = text.isNotBlank() && !isValid,
      supportingText = {
        val name = links.singleOrNull()?.let(Links::name)
        Text(if (text.isNotBlank() && !isValid) stringResource(R.string.bad_magnet) else name ?: stringResource(R.string.one_link_per_line))
      },
      trailingIcon = {
        if (text.isEmpty()) TextButton({ Links.clipboard(context)?.let { text = it.trim() } ?: app.news.tryEmit(context.getString(R.string.nothing_to_paste)) }) { Text(stringResource(R.string.paste)) }
        else TextButton({ text = "" }) { Text(stringResource(R.string.clear)) }
      },
      keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri))
    OptionRows(app, options) { options = it }
  }
}

/** What's in a torrent file, before it's added. */
@Composable
fun AddTorrentSheet(app: AppModel, torrent: InspectedTorrent, close: () -> Unit) {
  var options by remember(torrent) { mutableStateOf(AddOptions(app.settings.downloadLocation, app.settings.values.startAutomatically)) }
  val chosen = torrent.files.filter { it.index !in options.skipped }.sumOf { it.length }
  Sheet(
    stringResource(R.string.add_torrent), close,
    bottom = {
      Text(stringResource(R.string.will_download, Format.bytes(chosen)), Modifier.align(Alignment.CenterHorizontally), MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
      MainButton(stringResource(R.string.add), R.drawable.ic_add, chosen > 0 || torrent.files.all { it.length == 0L }) {
        app.place(options.place) {
          app.add(torrent, options.cleaned().copy(place = it))
          close()
        }
      }
    },
  ) {
    Row(Modifier.padding(horizontal = 4.dp), Arrangement.spacedBy(16.dp), Alignment.CenterVertically) {
      Box(Modifier.size(60.dp).clip(MaterialShapes.Cookie7Sided.toShape()).background(MaterialTheme.colorScheme.primaryContainer), Alignment.Center) {
        Icon(painterResource(if (torrent.files.size > 1) R.drawable.ic_folder else fileIcon(torrent.name)), null, Modifier.size(28.dp), MaterialTheme.colorScheme.onPrimaryContainer)
      }
      Column(Modifier.weight(1f)) {
        Text(torrent.name, style = MaterialTheme.typography.titleMedium, maxLines = 3, overflow = TextOverflow.Ellipsis)
        val parts = listOfNotNull(
          Format.bytes(torrent.totalSize), pluralStringResource(R.plurals.file_count, torrent.files.size, torrent.files.size),
          torrent.version?.let { if (it == "hybrid") stringResource(R.string.hybrid) else it.uppercase() }, if (torrent.isPrivate) stringResource(R.string.private_word) else null)
        Text(parts.joinToString(" · "), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
        torrent.comment?.takeIf { it.isNotBlank() }?.let { Text(it, color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall, maxLines = 2, overflow = TextOverflow.Ellipsis) }
      }
    }
    if (torrent.files.size > 1) Column {
      SectionTitle(stringResource(R.string.files)) {
        TextButton({ options = options.copy(skipped = emptySet()) }) { Text(stringResource(R.string.select_all)) }
        TextButton({ options = options.copy(skipped = torrent.files.map { it.index }.toSet()) }) { Text(stringResource(R.string.select_none)) }
      }
      FilePicker(torrent, options.skipped) { options = options.copy(skipped = it) }
    }
    OptionRows(app, options) { options = it }
  }
}

/** The files as a tree with a check mark for each file and folder. */
@Composable
private fun FilePicker(torrent: InspectedTorrent, skipped: Set<Int>, change: (Set<Int>) -> Unit) {
  val haptics = LocalHaptics.current
  var open by remember { mutableStateOf(emptySet<String>()) }
  val tree = remember(torrent) { FileNode.tree(torrent.files) }
  val rows = tree.rows(open)
  // A list of its own, because some torrents have thousands of files.
  LazyColumn(Modifier.fillMaxWidth().heightIn(max = 300.dp).clip(MaterialTheme.shapes.largeIncreased).background(card)) {
    itemsIndexed(rows, { _, row -> row.first.id }) { _, (node, depth) ->
      val left = node.indices.count { it in skipped }
      val state = if (left == 0) ToggleableState.On else if (left == node.indices.size) ToggleableState.Off else ToggleableState.Indeterminate
      fun toggle() {
        haptics.switched(state == ToggleableState.Off)
        change(if (state == ToggleableState.Off) skipped - node.indices.toSet() else skipped + node.indices)
      }
      Row(
        Modifier.animateItem().fillMaxWidth().clickable(role = Role.Checkbox) { if (node.isFolder) open = if (node.id in open) open - node.id else open + node.id else toggle() }
          .heightIn(min = 52.dp).padding(start = 4.dp + 18.dp * depth, end = 16.dp),
        verticalAlignment = Alignment.CenterVertically,
      ) {
        TriStateCheckbox(state, ::toggle)
        Icon(
          painterResource(if (node.isFolder) (if (node.id in open) R.drawable.ic_folder_open else R.drawable.ic_folder) else fileIcon(node.name)), null, Modifier.size(22.dp),
          if (node.isFolder) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant)
        Text(node.name, Modifier.weight(1f).padding(horizontal = 10.dp), style = MaterialTheme.typography.bodyMedium, maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
        Text(Format.bytes(node.length), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
        if (node.isFolder) Icon(painterResource(if (node.id in open) R.drawable.ic_expand_less else R.drawable.ic_expand_more), null, Modifier.padding(start = 4.dp).size(20.dp), MaterialTheme.colorScheme.outline)
      }
    }
  }
}

@Composable
fun AddFeedSheet(app: AppModel, draft: String, close: () -> Unit) {
  var address by rememberSaveable { mutableStateOf(draft) }
  var filter by rememberSaveable { mutableStateOf("") }
  val isValid = Regex("^https?://[^\\s/]+.*", RegexOption.IGNORE_CASE).matches(address.trim())
  fun add() {
    if (!isValid) return
    app.swirl.feeds.add(address.trim(), filter.trim())
    app.show(Tab.feeds)
    close()
  }
  Sheet(stringResource(R.string.add_feed), close, bottom = { MainButton(stringResource(R.string.subscribe), R.drawable.ic_rss, isValid, ::add) }) {
    OutlinedTextField(
      address, { address = it }, Modifier.fillMaxWidth(), label = { Text(stringResource(R.string.feed_url)) }, placeholder = { Text("https://example.org/rss") }, singleLine = true,
      shape = MaterialTheme.shapes.large, leadingIcon = { Icon(painterResource(R.drawable.ic_link), null) }, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri, imeAction = ImeAction.Next))
    OutlinedTextField(
      filter, { filter = it }, Modifier.fillMaxWidth(), label = { Text(stringResource(R.string.auto_download)) }, placeholder = { Text(stringResource(R.string.optional_keywords)) }, singleLine = true,
      shape = MaterialTheme.shapes.large, leadingIcon = { Icon(painterResource(R.drawable.ic_bolt), null) }, supportingText = { Text(stringResource(R.string.auto_download_rule)) },
      keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done), keyboardActions = KeyboardActions(onDone = { add() }))
  }
}
