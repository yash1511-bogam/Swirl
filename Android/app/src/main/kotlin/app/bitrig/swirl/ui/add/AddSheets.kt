package app.bitrig.swirl.ui.add

import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Button as MaterialButton
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialShapes
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.toShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.ReadOnlyComposable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.semantics.toggleableState
import androidx.compose.ui.state.ToggleableState
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.TextUnit
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.FilePriority
import app.bitrig.swirl.engine.InspectedTorrent
import app.bitrig.swirl.engine.TransferPriority
import app.bitrig.swirl.feel.Haptic
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.feel.Springs
import app.bitrig.swirl.store.SaveLocation
import app.bitrig.swirl.store.Tab
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.system.Links
import app.bitrig.swirl.ui.AddOptions
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.feeds.feedRights
import app.bitrig.swirl.ui.feeds.lookOnlyFeedWords
import app.bitrig.swirl.ui.media.WebLinksNotice
import app.bitrig.swirl.ui.categories.categoriesOf
import app.bitrig.swirl.ui.detail.FileNode
import app.bitrig.swirl.ui.detail.priorityIcon
import app.bitrig.swirl.ui.detail.rows
import app.bitrig.swirl.ui.parts.Card
import app.bitrig.swirl.ui.parts.DropdownMenu
import app.bitrig.swirl.ui.parts.FilterChip
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.IconButton
import app.bitrig.swirl.ui.parts.OutlinedTextField
import app.bitrig.swirl.ui.parts.SectionTitle
import app.bitrig.swirl.ui.parts.Sheet
import app.bitrig.swirl.ui.parts.SwitchRow
import app.bitrig.swirl.ui.parts.TextButton
import app.bitrig.swirl.ui.parts.TextDialog
import app.bitrig.swirl.ui.parts.TriStateCheckbox
import app.bitrig.swirl.ui.parts.card
import app.bitrig.swirl.ui.parts.fileIcon
import app.bitrig.swirl.ui.parts.icon
import app.bitrig.swirl.ui.parts.paper
import app.bitrig.swirl.ui.parts.title
import app.bitrig.swirl.ui.theme.isMaterial
import app.bitrig.swirl.ui.transfers.PriorityPicker

/** The options that every new transfer has. */
@Composable
private fun ColumnScope.OptionRows(app: AppModel, options: AddOptions, isPrivate: Boolean = false, adding: Adding? = null, change: (AddOptions) -> Unit) {
  if (!isMaterial) return AppleOptions(app, options, isPrivate, adding, change)
  val hasCategories = categoriesOf(app).isNotEmpty()
  Group {
    row { PlaceRow(app, options.place, server = true) { change(options.copy(place = it, placeIsChosen = true)) } }
    if (hasCategories) row { CategoryRow(app, options, adding, change) }
    row { SwitchRow(stringResource(R.string.start_now), options.startNow, icon = R.drawable.ic_play) { change(options.copy(startNow = it)) } }
    row { SwitchRow(stringResource(R.string.sequential_option), options.sequential, icon = R.drawable.ic_queue) { change(options.copy(sequential = it)) } }
  }
  if (options.place is SaveLocation.Cloud) Note(stringResource(R.string.cloud_note))
  AlsoSendTo(app, options, change)
  CloudAddRows(app, options, isPrivate, change)
  Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
    SectionTitle(stringResource(R.string.priority))
    PriorityPicker(options.priority) { change(options.copy(priority = it)) }
  }
  OutlinedTextField(
    options.labels.joinToString(", "), { change(options.copy(labels = it.split(","))) }, Modifier.fillMaxWidth(), label = { Text(stringResource(R.string.labels_optional)) },
    placeholder = { Text("Linux ISOs") }, singleLine = true, shape = MaterialTheme.shapes.large, leadingIcon = { Icon(painterResource(R.drawable.ic_label), null) })
}

/** The same on one card, with the labels there are to choose from. */
@Composable
private fun AppleOptions(app: AppModel, options: AddOptions, isPrivate: Boolean, adding: Adding?, change: (AddOptions) -> Unit) {
  val state by app.transfers.state.collectAsStateWithLifecycle()
  val haptics = LocalHaptics.current
  var isNaming by remember { mutableStateOf(false) }
  val hasCategories = categoriesOf(app).isNotEmpty()
  Group {
    row { PlaceRow(app, options.place, hasNote = true, server = true) { change(options.copy(place = it, placeIsChosen = true)) } }
    if (hasCategories) row { CategoryRow(app, options, adding, change) }
    row {
      MenuRow(stringResource(R.string.priority), {
        Icon(painterResource(options.priority.icon), null, Modifier.size(20.dp))
        Text(stringResource(options.priority.title), style = MaterialTheme.typography.bodyLarge)
      }) { close ->
        TransferPriority.entries.forEach { priority ->
          MenuItem(priority.icon, stringResource(priority.title), priority == options.priority) {
            if (priority != options.priority) haptics.select()
            change(options.copy(priority = priority))
            close()
          }
        }
      }
    }
    row { SwitchRow(stringResource(R.string.start_now), options.startNow) { change(options.copy(startNow = it)) } }
    row { SwitchRow(stringResource(R.string.sequential_option), options.sequential) { change(options.copy(sequential = it)) } }
    row {
      Column(Modifier.fillMaxWidth().padding(start = 20.dp, end = 20.dp, top = 14.dp, bottom = 10.dp), Arrangement.spacedBy(4.dp)) {
        Text(stringResource(R.string.labels), style = MaterialTheme.typography.bodyLarge)
        FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
          (state.labels.map { it.name } + options.labels).distinct().sortedWith(String.CASE_INSENSITIVE_ORDER).forEach { name ->
            val isOn = name in options.labels
            FilterChip(
              isOn,
              {
                haptics.select()
                change(options.copy(labels = if (isOn) options.labels - name else options.labels + name))
              }, { Text(name) }, leadingIcon = { Icon(painterResource(R.drawable.ic_line_tag), null, Modifier.size(18.dp)) }, isOnCard = true)
          }
          FilterChip(false, { isNaming = true }, { Text(stringResource(R.string.new_label_dots)) }, leadingIcon = { Icon(painterResource(R.drawable.ic_add), null, Modifier.size(18.dp)) }, isOnCard = true)
        }
      }
    }
  }
  AlsoSendTo(app, options, change)
  CloudAddRows(app, options, isPrivate, change)
  if (isNaming) TextDialog(stringResource(R.string.new_label), "", stringResource(R.string.label_name), stringResource(R.string.add), { isNaming = false }) { name ->
    isNaming = false
    haptics.select()
    change(options.copy(labels = (options.labels + name).distinct()))
  }
}

private fun AddOptions.cleaned() = copy(labels = labels.map(String::trim).filter(String::isNotEmpty).distinct())

/**
 * What a page or sheet is there for.
 * @param appleIcon The icon in Swirl's own look, where most of these have none.
 * @param detail What it will do, below its name. Only in Swirl's own look.
 * @param isOnCard Whether it's the last thing on a card. Only matters in Swirl's own look.
 */
@Composable
fun MainButton(text: String, icon: Int, isEnabled: Boolean = true, appleIcon: Int? = null, detail: String? = null, isOnCard: Boolean = false, act: () -> Unit) {
  if (!isMaterial) return BigButton(text, appleIcon, isEnabled, detail, isOnCard, act)
  MaterialButton(act, ButtonDefaults.shapes(), Modifier.fillMaxWidth().heightIn(min = ButtonDefaults.MediumContainerHeight), isEnabled) {
    Icon(painterResource(icon), null, Modifier.size(24.dp))
    Text(text, Modifier.padding(start = 12.dp), style = MaterialTheme.typography.titleMedium)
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
      MainButton(stringResource(R.string.add), R.drawable.ic_add, isValid, R.drawable.ic_arrow_down) {
        app.place(options.place) {
          app.addMagnets(links, options.cleaned().copy(place = it))
          close()
        }
      }
    },
  ) {
    fun paste() {
      val copied = Links.clipboard(context)
      if (copied != null) text = copied.trim() else app.news.tryEmit(app.getString(R.string.nothing_to_paste))
    }
    if (!isMaterial) MagnetCard(text, { text = it }, links, isValid, ::paste)
    else OutlinedTextField(
      text, { text = it }, Modifier.fillMaxWidth(), label = { Text(stringResource(R.string.magnet_links)) }, placeholder = { Text("magnet:?xt=urn:btih:…") }, minLines = 3, maxLines = 6,
      textStyle = MaterialTheme.typography.bodyMedium.copy(fontFamily = FontFamily.Monospace), shape = MaterialTheme.shapes.large, isError = text.isNotBlank() && !isValid,
      supportingText = {
        val name = links.singleOrNull()?.let(Links::name)
        Text(if (text.isNotBlank() && !isValid) stringResource(R.string.bad_magnet) else name ?: stringResource(R.string.one_link_per_line))
      },
      trailingIcon = {
        if (text.isEmpty()) TextButton(::paste) { Text(stringResource(R.string.paste)) }
        else TextButton({ text = "" }) { Text(stringResource(R.string.clear)) }
      },
      keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri))
    // Links to the web go to Downloads, which finds out what they are (ui/media/WebParts.kt).
    WebLinksNotice(app, text, close)
    OptionRows(app, options, adding = Adding.of(links)) { options = it }
  }
}

/** Links as they're typed, with what they're called below them. */
@Composable
private fun MagnetCard(text: String, change: (String) -> Unit, links: List<String>, isValid: Boolean, paste: () -> Unit) {
  val focus = remember { FocusRequester() }
  LaunchedEffect(Unit) { if (text.isEmpty()) focus.requestFocus() }
  val names = links.mapNotNull(Links::name).distinct()
  Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
    Card {
      PlainField(
        text, change, stringResource(R.string.magnet_links), Modifier.fillMaxWidth().focusRequester(focus).padding(horizontal = 20.dp, vertical = 14.dp), "magnet:?xt=urn:btih:…",
        style = codeStyle, lines = 3..7, keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, keyboardType = KeyboardType.Uri))
      if (text.isEmpty() || names.isNotEmpty()) Line(20.dp, 20.dp)
      if (text.isEmpty()) PasteButton(Modifier.padding(horizontal = 20.dp, vertical = 4.dp), paste)
      names.forEachIndexed { index, name ->
        if (index > 0) Line(64.dp, 20.dp)
        Row(Modifier.fillMaxWidth().heightIn(min = 52.dp).padding(horizontal = 20.dp, vertical = 8.dp), Arrangement.spacedBy(16.dp), Alignment.CenterVertically) {
          Icon(painterResource(R.drawable.ic_link), null, Modifier.size(24.dp), MaterialTheme.colorScheme.primary)
          Text(name, style = MaterialTheme.typography.bodyLarge, maxLines = 2, overflow = TextOverflow.Ellipsis)
        }
      }
    }
    if (text.isNotBlank() && !isValid) Note(stringResource(R.string.bad_magnet), isWarning = true) else Footer(stringResource(R.string.one_link_per_line))
  }
}

/** For links and addresses, whose every character counts. */
internal val codeStyle: TextStyle
  @Composable @ReadOnlyComposable get() = MaterialTheme.typography.bodyMedium.copy(fontFamily = FontFamily.Monospace, letterSpacing = TextUnit.Unspecified)

/** What's in a torrent file, before it's added. */
@Composable
fun AddTorrentSheet(app: AppModel, torrent: InspectedTorrent, close: () -> Unit) {
  var options by remember(torrent) { mutableStateOf(AddOptions(app.settings.downloadLocation, app.settings.values.startAutomatically)) }
  val chosen = torrent.files.filter { it.index !in options.skipped }.sumOf { it.length }
  // What its pieces need on this device for the files that are chosen. Fewer files never need more.
  var needed by remember(torrent) { mutableStateOf(torrent.temporarySpace) }
  LaunchedEffect(torrent, options.skipped) { if (torrent.temporarySpace != null) needed = app.temporarySpace(torrent, options.skipped) }
  // Its pieces wait on this device on their way to the cloud, and there has to be room for them.
  val space = needed?.takeIf { options.place is SaveLocation.Cloud }
  val adding = remember(torrent) { Adding.of(torrent) }
  Sheet(
    stringResource(R.string.add_torrent), close,
    bottom = {
      val summary = stringResource(R.string.will_download, Format.bytes(chosen))
      if (isMaterial) Text(summary, Modifier.align(Alignment.CenterHorizontally), MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
      MainButton(stringResource(R.string.add), R.drawable.ic_add, (chosen > 0 || torrent.files.all { it.length == 0L }) && (space?.missing ?: 0L) == 0L, R.drawable.ic_arrow_down, summary) {
        app.place(options.place) {
          app.add(torrent, options.cleaned().copy(place = it), needed)
          close()
        }
      }
    },
  ) {
    fun rank(files: List<Int>, priority: FilePriority) {
      options = if (priority == FilePriority.skip) options.copy(skipped = options.skipped + files)
      else options.copy(skipped = options.skipped - files.toSet(), filePriorities = options.filePriorities - files.toSet() + if (priority == FilePriority.normal) emptyMap() else files.associateWith { priority.raw })
    }
    val facts = listOfNotNull(
      Format.bytes(torrent.totalSize), pluralStringResource(R.plurals.file_count, torrent.files.size, torrent.files.size),
      torrent.version?.let { if (it == "hybrid") stringResource(R.string.hybrid) else it.uppercase() }, if (torrent.isPrivate) stringResource(R.string.private_word) else null).joinToString(" · ")
    if (!isMaterial) {
      TorrentCard(torrent, facts)
      OptionRows(app, options, torrent.isPrivate, adding) { options = it }
      space?.let { TemporarySpaceNote(it) }
      if (torrent.files.size > 1) FileCard(torrent, options.skipped, options.filePriorities, { options = options.copy(skipped = it) }, ::rank)
      return@Sheet
    }
    Row(Modifier.padding(horizontal = 4.dp), Arrangement.spacedBy(16.dp), Alignment.CenterVertically) {
      Box(Modifier.size(60.dp).clip(MaterialShapes.Cookie7Sided.toShape()).background(MaterialTheme.colorScheme.primaryContainer), Alignment.Center) {
        Icon(painterResource(if (torrent.files.size > 1) R.drawable.ic_folder else fileIcon(torrent.name)), null, Modifier.size(28.dp), MaterialTheme.colorScheme.onPrimaryContainer)
      }
      Column(Modifier.weight(1f)) {
        Text(torrent.name, style = MaterialTheme.typography.titleMedium, maxLines = 3, overflow = TextOverflow.Ellipsis)
        Text(facts, color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
        torrent.comment?.takeIf { it.isNotBlank() }?.let { Text(it, color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall, maxLines = 2, overflow = TextOverflow.Ellipsis) }
      }
    }
    if (torrent.files.size > 1) Column {
      SectionTitle(stringResource(R.string.files)) {
        TextButton({ options = options.copy(skipped = emptySet()) }) { Text(stringResource(R.string.select_all)) }
        TextButton({ options = options.copy(skipped = torrent.files.map { it.index }.toSet()) }) { Text(stringResource(R.string.select_none)) }
      }
      FilePicker(torrent, options.skipped, options.filePriorities, { options = options.copy(skipped = it) }, ::rank)
      Text(stringResource(R.string.file_priority_hint), Modifier.padding(horizontal = 16.dp, vertical = 8.dp), MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
    }
    OptionRows(app, options, torrent.isPrivate, adding) { options = it }
    space?.let { TemporarySpaceNote(it) }
  }
}

@Composable
private fun TorrentCard(torrent: InspectedTorrent, facts: String) = Card {
  Row(Modifier.fillMaxWidth().padding(20.dp), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
    val accent = MaterialTheme.colorScheme.primary
    IconTile(if (torrent.files.size > 1) R.drawable.ic_folder else fileIcon(torrent.name), accent, back = accent.copy(alpha = 0.12f), size = 56.dp, corner = 16.dp)
    Column(Modifier.weight(1f), Arrangement.spacedBy(3.dp)) {
      Text(torrent.name, style = MaterialTheme.typography.titleMedium, maxLines = 6, overflow = TextOverflow.Ellipsis)
      Text(facts, color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
      torrent.comment?.takeIf { it.isNotBlank() }?.let { Text(it, color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall, maxLines = 3, overflow = TextOverflow.Ellipsis) }
    }
  }
}

private fun List<FileNode>.folders(): List<String> = flatMap { node -> if (node.isFolder) listOf(node.id) + node.children.orEmpty().folders() else emptyList() }

/** The priority of a file, or of everything in a folder where that's the same. */
private fun FileNode.level(skipped: Set<Int>, priorities: Map<Int, Int>): FilePriority? =
  indices.map { if (it in skipped) FilePriority.skip else FilePriority.of(priorities[it] ?: FilePriority.normal.raw) }.distinct().singleOrNull()

/** Its size, and its priority where that isn't the usual one. */
@Composable
private fun sizeAndLevel(node: FileNode, level: FilePriority?): String =
  listOfNotNull(Format.bytes(node.length), level?.takeIf { it != FilePriority.normal && it != FilePriority.skip }?.let { stringResource(it.title) }).joinToString(" · ")

/** The priorities a file or folder can have, which holding it opens. */
@Composable
private fun LevelMenu(isOpen: Boolean, level: FilePriority?, close: () -> Unit, rank: (FilePriority) -> Unit) {
  val haptics = LocalHaptics.current
  DropdownMenu(isOpen, close) {
    FilePriority.entries.forEach { priority ->
      if (priority == FilePriority.skip) MenuLine()
      MenuItem(if (priority == FilePriority.skip) R.drawable.ic_close else priorityIcon(priority), stringResource(priority.title), level == priority) {
        close()
        haptics.select()
        rank(priority)
      }
    }
  }
}

/** The files on a card of their own, with all folders open. */
@Composable
private fun FileCard(torrent: InspectedTorrent, skipped: Set<Int>, priorities: Map<Int, Int>, change: (Set<Int>) -> Unit, rank: (List<Int>, FilePriority) -> Unit) {
  val haptics = LocalHaptics.current
  var closed by remember(torrent) { mutableStateOf(emptySet<String>()) }
  val tree = remember(torrent) { FileNode.tree(torrent.files) }
  val folders = remember(tree) { tree.folders().toSet() }
  val rows = remember(tree, closed) { tree.rows(folders - closed) }

  @Composable
  fun FileRow(index: Int, node: FileNode, depth: Int, modifier: Modifier = Modifier) = Column(modifier) {
    val inset = 20.dp * depth
    if (index > 0) Line(84.dp + inset, 20.dp)
    val left = node.indices.count { it in skipped }
    val state = if (left == 0) ToggleableState.On else if (left == node.indices.size) ToggleableState.Off else ToggleableState.Indeterminate
    var hasMenu by remember { mutableStateOf(false) }
    val level = node.level(skipped, priorities)
    val hold = stringResource(R.string.priority)
    Row(Modifier.fillMaxWidth().padding(start = inset), verticalAlignment = Alignment.CenterVertically) {
      Row(
        Modifier.weight(1f).combinedClickable(role = Role.Checkbox, onLongClickLabel = hold, onLongClick = {
          haptics.lift()
          hasMenu = true
        }) {
          haptics.switched(state == ToggleableState.Off)
          change(if (state == ToggleableState.Off) skipped - node.indices.toSet() else skipped + node.indices)
        }.semantics { toggleableState = state }.heightIn(min = 60.dp).padding(start = 20.dp, end = if (node.isFolder) 4.dp else 20.dp, top = 8.dp, bottom = 8.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically,
      ) {
        TriStateCheckbox(state, null)
        Icon(painterResource(if (node.isFolder) R.drawable.ic_folder else fileIcon(node.name)), null, Modifier.size(24.dp), MaterialTheme.colorScheme.onSurfaceVariant)
        Column(Modifier.weight(1f), Arrangement.spacedBy(2.dp)) {
          Text(node.name, style = MaterialTheme.typography.bodyLarge, maxLines = 2, overflow = TextOverflow.Ellipsis)
          Text(sizeAndLevel(node, level), color = MaterialTheme.colorScheme.onSurfaceVariant, style = captionStyle)
        }
        LevelMenu(hasMenu, level, { hasMenu = false }) { rank(node.indices, it) }
      }
      if (node.isFolder) {
        val isOpen = node.id !in closed
        val turn by animateFloatAsState(if (isOpen) 0f else -90f, Springs.light(), label = "folder")
        val word = stringResource(if (isOpen) R.string.expanded else R.string.collapsed)
        IconButton({ closed = if (isOpen) closed + node.id else closed - node.id }, Modifier.padding(end = 8.dp).semantics { stateDescription = word }) {
          Icon(painterResource(R.drawable.ic_expand_more), stringResource(R.string.show_files), Modifier.size(24.dp).rotate(turn), MaterialTheme.colorScheme.outline)
        }
      }
    }
  }

  Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
    Row(Modifier.fillMaxWidth().padding(start = 20.dp, end = 12.dp).takes(24.dp), verticalAlignment = Alignment.CenterVertically) {
      Text(stringResource(R.string.files), Modifier.weight(1f).semantics { heading() }, MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
      TextButton({ change(emptySet()) }) { Text(stringResource(R.string.select_all), style = MaterialTheme.typography.bodyMedium) }
      Text("·", Modifier.clearAndSetSemantics {}, MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
      TextButton({ change(torrent.files.map { it.index }.toSet()) }) { Text(stringResource(R.string.select_none), style = MaterialTheme.typography.bodyMedium) }
    }
    // Some torrents have thousands of files, which need a list of their own that only makes the rows that show.
    if (torrent.files.size + folders.size <= 80) Card { rows.forEachIndexed { index, (node, depth) -> key(node.id) { FileRow(index, node, depth) } } }
    else LazyColumn(Modifier.fillMaxWidth().heightIn(max = 480.dp).paper()) { itemsIndexed(rows, { _, row -> row.first.id }) { index, (node, depth) -> FileRow(index, node, depth, Modifier.animateItem()) } }
    Text(stringResource(R.string.file_priority_hint), Modifier.padding(horizontal = 20.dp), MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
  }
}

/** The files as a tree with a check mark for each file and folder. Holding one chooses its priority. */
@Composable
private fun FilePicker(torrent: InspectedTorrent, skipped: Set<Int>, priorities: Map<Int, Int>, change: (Set<Int>) -> Unit, rank: (List<Int>, FilePriority) -> Unit) {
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
      var hasMenu by remember { mutableStateOf(false) }
      val level = node.level(skipped, priorities)
      Row(
        Modifier.animateItem().fillMaxWidth().combinedClickable(role = Role.Checkbox, onLongClickLabel = stringResource(R.string.priority), onLongClick = {
          haptics.lift()
          hasMenu = true
        }) { if (node.isFolder) open = if (node.id in open) open - node.id else open + node.id else toggle() }
          .heightIn(min = 52.dp).padding(start = 4.dp + 16.dp * depth, end = 16.dp),
        verticalAlignment = Alignment.CenterVertically,
      ) {
        TriStateCheckbox(state, ::toggle)
        Icon(
          painterResource(if (node.isFolder) (if (node.id in open) R.drawable.ic_folder_open else R.drawable.ic_folder) else fileIcon(node.name)), null, Modifier.size(22.dp),
          if (node.isFolder) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant)
        Text(node.name, Modifier.weight(1f).padding(horizontal = 12.dp), style = MaterialTheme.typography.bodyMedium, maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
        Text(sizeAndLevel(node, level), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
        LevelMenu(hasMenu, level, { hasMenu = false }) { rank(node.indices, it) }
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
  // Which feeds a server follows is the server's setting.
  val rights = feedRights(app)
  val lookOnly = lookOnlyFeedWords(app, rights)
  fun add() {
    if (!isValid || !rights.changes) return
    app.swirl.feeds.add(address.trim(), filter.trim()) { app.felt.tryEmit(Haptic.Success) }
    app.show(Tab.feeds)
    close()
  }
  Sheet(stringResource(R.string.add_feed), close, bottom = { MainButton(stringResource(R.string.subscribe), R.drawable.ic_rss, isValid && rights.changes, act = ::add) }) {
    lookOnly?.let { Note(it) }
    if (!isMaterial) return@Sheet FeedFields(address, { address = it }, filter, { filter = it }, ::add)
    OutlinedTextField(
      address, { address = it }, Modifier.fillMaxWidth(), label = { Text(stringResource(R.string.feed_url)) }, placeholder = { Text("https://example.org/rss") }, singleLine = true,
      shape = MaterialTheme.shapes.large, leadingIcon = { Icon(painterResource(R.drawable.ic_link), null) }, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri, imeAction = ImeAction.Next))
    OutlinedTextField(
      filter, { filter = it }, Modifier.fillMaxWidth(), label = { Text(stringResource(R.string.auto_download)) }, placeholder = { Text(stringResource(R.string.optional_keywords)) }, singleLine = true,
      shape = MaterialTheme.shapes.large, leadingIcon = { Icon(painterResource(R.drawable.ic_bolt), null) }, supportingText = { Text(stringResource(R.string.auto_download_rule)) },
      keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done), keyboardActions = KeyboardActions(onDone = { add() }))
  }
}

@Composable
private fun ColumnScope.FeedFields(address: String, setAddress: (String) -> Unit, filter: String, setFilter: (String) -> Unit, add: () -> Unit) {
  val context = LocalContext.current
  val focus = remember { FocusRequester() }
  LaunchedEffect(Unit) { if (address.isEmpty()) focus.requestFocus() }
  Card {
    PlainField(
      address, setAddress, stringResource(R.string.feed_url), Modifier.fillMaxWidth().focusRequester(focus).heightIn(min = 54.dp).padding(horizontal = 20.dp, vertical = 8.dp), "https://example.org/rss",
      keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, keyboardType = KeyboardType.Uri, imeAction = ImeAction.Next))
    Line(20.dp, 20.dp)
    PasteButton(Modifier.padding(horizontal = 20.dp, vertical = 4.dp)) { Links.clipboard(context)?.let { setAddress(it.trim()) } }
  }
  FilterField(filter, setFilter, add)
}

/** The words that make a feed download by itself. */
@Composable
internal fun FilterField(filter: String, change: (String) -> Unit, done: () -> Unit) = Column {
  SectionTitle(stringResource(R.string.auto_download))
  Card {
    PlainField(
      filter, change, stringResource(R.string.auto_download), Modifier.fillMaxWidth().heightIn(min = 54.dp).padding(horizontal = 20.dp, vertical = 8.dp), stringResource(R.string.optional_keywords),
      keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, imeAction = ImeAction.Done), done = done)
  }
  Footer(stringResource(R.string.auto_download_words), Modifier.padding(top = 8.dp))
}
