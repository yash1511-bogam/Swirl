package app.bitrig.swirl.ui.media

import android.content.Intent
import android.content.res.Resources
import android.os.Build
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalResources
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.collapse
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.expand
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.core.net.toUri
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.EngineException
import app.bitrig.swirl.engine.MediaItem
import app.bitrig.swirl.engine.PageLinks
import app.bitrig.swirl.engine.PageOffer
import app.bitrig.swirl.engine.WebDownload
import app.bitrig.swirl.engine.remote.RemoteRight
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.feel.SwipeOption
import app.bitrig.swirl.feel.SwipeRow
import app.bitrig.swirl.service.WebDownloadRules
import app.bitrig.swirl.store.SaveLocation
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.system.keepingUnits
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.add.MainButton
import app.bitrig.swirl.ui.add.MenuItem
import app.bitrig.swirl.ui.add.Note
import app.bitrig.swirl.ui.add.PlaceRow
import app.bitrig.swirl.ui.add.captionStyle
import app.bitrig.swirl.ui.add.touchCard
import app.bitrig.swirl.ui.cloud.SecretField
import app.bitrig.swirl.ui.detail.SpeedLimitLine
import app.bitrig.swirl.ui.parts.AlertDialog
import app.bitrig.swirl.ui.parts.Bar
import app.bitrig.swirl.ui.parts.Card
import app.bitrig.swirl.ui.parts.DropdownMenu
import app.bitrig.swirl.ui.parts.FilledTonalButton
import app.bitrig.swirl.ui.parts.FilterChip
import app.bitrig.swirl.ui.parts.FittingText
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.IconButton
import app.bitrig.swirl.ui.parts.LoadingIndicator
import app.bitrig.swirl.ui.parts.LocalMayChange
import app.bitrig.swirl.ui.parts.OutlinedTextField
import app.bitrig.swirl.ui.parts.SegmentedControl
import app.bitrig.swirl.ui.parts.Sheet
import app.bitrig.swirl.ui.parts.StepperRow
import app.bitrig.swirl.ui.parts.SwitchRow
import app.bitrig.swirl.ui.parts.TextButton
import app.bitrig.swirl.ui.parts.card
import app.bitrig.swirl.ui.parts.fileIcon
import app.bitrig.swirl.ui.parts.shorter
import app.bitrig.swirl.ui.remote.shownRight
import app.bitrig.swirl.ui.theme.LocalStatusColors
import app.bitrig.swirl.ui.theme.isMaterial
import app.bitrig.swirl.ui.theme.isTinyWindow
import java.io.File
import java.text.DateFormat
import java.text.NumberFormat
import java.util.Date
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

// Files from the web in Downloads, in both looks: they're made of the controls in ui/parts, which have both.

/** Which downloads the list shows. */
enum class DownloadsFilter(val title: Int) { all(R.string.downloads_all), media(R.string.video_audio), files(R.string.downloads_files) }

/** A download of either kind, for one list. */
sealed interface DownloadEntry {
  val key: String
  val title: String
  /** Seconds since 1970. */
  val added: Double

  data class Media(val item: MediaItem) : DownloadEntry {
    override val key get() = "media-" + item.id
    override val title get() = item.title
    override val added get() = item.addedAt
  }

  data class Web(val download: WebDownload) : DownloadEntry {
    override val key get() = "web-" + download.id
    override val title get() = download.name
    override val added get() = download.added
  }

  companion object {
    /** The newest first, and what was added together, such as a numbered series, in the order of the queue. */
    fun list(media: List<MediaItem>, web: List<WebDownload>, filter: DownloadsFilter, query: String): List<DownloadEntry> {
      val words = query.trim()
      val all = buildList {
        if (filter != DownloadsFilter.files) addAll(media.matching(words).map { Media(it) })
        if (filter != DownloadsFilter.media) addAll(web.filter { words.isEmpty() || it.name.contains(words, true) || it.url.toUri().host?.contains(words, true) == true }.map { Web(it) })
      }
      return all.withIndex().sortedWith(compareByDescending<IndexedValue<DownloadEntry>> { kotlin.math.floor(it.value.added) }.thenBy { it.index }).map { it.value }
    }
  }
}

/** The filter above the list, and Clear Finished for what it shows. */
@Composable
internal fun DownloadsHeader(app: AppModel, filter: DownloadsFilter, hasFinished: Boolean, choose: (DownloadsFilter) -> Unit, modifier: Modifier = Modifier) {
  val haptics = LocalHaptics.current
  Row(modifier.fillMaxWidth(), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
    SegmentedControl(DownloadsFilter.entries, filter, { stringResource(it.title) }, Modifier.weight(1f)) {
      if (it != filter) haptics.select()
      choose(it)
    }
    if (hasFinished) TextButton({
      if (filter != DownloadsFilter.files) app.swirl.media.removeFinished()
      if (filter != DownloadsFilter.media) app.swirl.web.removeFinished()
    }) { Text(stringResource(R.string.clear_finished), style = MaterialTheme.typography.bodyMedium) }
  }
}

// Words

/** How a web download is going, from all of it to the least, for one line that leaves out what matters least first. */
internal fun WebDownload.details(resources: Resources): List<String> {
  val part = progress?.let { Format.percent(it) }
  val amount = size?.let { resources.getString(R.string.of_amount, Format.bytes(received), Format.bytes(it)) } ?: Format.bytes(received)
  val started = amount.takeIf { received > 0 }
  return when (state) {
    WebDownload.State.queued -> listOfNotNull(reason) + shorter(listOf(resources.getString(if (isHeld) R.string.waiting else R.string.queued), part, started), listOf(2, 1))
    WebDownload.State.connecting -> shorter(listOf(resources.getString(R.string.web_connecting), part, started), listOf(2, 1))
    WebDownload.State.downloading -> {
      if (received <= 0 && speed < 1) return listOf(resources.getString(R.string.preparing))
      val rate = if (speed >= 1) Format.rate(speed) else null
      val lanes = this.lanes.size.takeIf { it > 1 }?.let { resources.getString(R.string.web_connections_count, it) }
      val mirrors = sources.count { it.state == "inUse" }.takeIf { it > 1 }?.let { resources.getString(R.string.web_mirrors_count, it) }
      val time = timeLeft?.takeIf { it >= 1 }?.let { Format.eta(it) }
      shorter(listOf(part, amount, rate, lanes, mirrors, time?.let { resources.getString(R.string.time_remaining, it) }), listOf(4, 3, 1)) + shorter(listOf(part, rate, time), listOf(2, 1))
    }
    WebDownload.State.paused -> shorter(listOf(resources.getString(R.string.paused), part, started), listOf(2, 1))
    WebDownload.State.checking -> listOf(resources.getString(R.string.checking_percent, Format.percent(checked ?: 0.0)))
    WebDownload.State.done -> {
      val size = (size ?: received.takeIf { it > 0 })?.let(Format::bytes)
      shorter(listOf(size, checkLine), listOf(0)) + shorter(listOf(size, url.toUri().host), listOf(1))
    }
    WebDownload.State.failed -> listOf(error ?: resources.getString(R.string.error))
  }.filter { it.isNotEmpty() }.distinct().ifEmpty { listOf(resources.getString(R.string.done)) }
}

/** What a link is taken as, for choosing. */
internal fun kindTitle(kind: String) = when (kind) {
  "magnet" -> R.string.web_kind_magnet
  "torrent" -> R.string.web_kind_torrent
  "metalink" -> R.string.web_kind_metalink
  "videoPage" -> R.string.web_kind_video
  "page" -> R.string.web_kind_page
  else -> R.string.web_kind_file
}

internal fun kindIcon(kind: String) = when (kind) {
  "magnet" -> R.drawable.ic_link
  "torrent" -> R.drawable.ic_swap
  "metalink" -> R.drawable.ic_rows
  "videoPage" -> R.drawable.ic_video_library
  "page" -> R.drawable.ic_line_grid
  else -> R.drawable.ic_file
}

/** The kinds of files a page links to, as headings. */
internal fun pageKindTitle(kind: String) = when (kind) {
  "program" -> R.string.web_programs
  "archive" -> R.string.web_archives
  "diskImage" -> R.string.web_disk_images
  "document" -> R.string.web_documents
  "image" -> R.string.web_pictures
  "video" -> R.string.web_videos
  "audio" -> R.string.web_audio
  "torrent" -> R.string.web_torrents
  "text" -> R.string.web_text
  else -> R.string.web_pages
}

/** The words of the add button for what the links are taken as. */
internal fun WebDraft.buttonTitle() = when {
  handler == "torrents" -> R.string.add_torrent
  handler == "webDownloads" && isSingle && kind == "file" -> R.string.download_file
  handler == "webDownloads" -> R.string.download_all
  else -> R.string.download
}

internal fun WebDraft.buttonDetail(resources: Resources): String? = when {
  size != null -> Format.bytes(size ?: 0)
  handler == "pageFiles" && pageFiles.isNotEmpty() -> resources.getString(R.string.files_count, pageFiles.size)
  handler == "webDownloads" && count > 1 -> resources.getString(R.string.files_count, count)
  else -> null
}

// Adding

/** What the links were found to be, and what else they can be taken as. */
@Composable
internal fun KindRow(composer: ComposerModel, modifier: Modifier = Modifier) {
  val draft = composer.web
  val facts = draft.facts ?: return
  val kind = draft.kind ?: return
  val haptics = LocalHaptics.current
  var isOpen by remember { mutableStateOf(false) }
  val quiet = MaterialTheme.colorScheme.onSurfaceVariant
  Card(modifier.fillMaxWidth()) {
    Row(Modifier.fillMaxWidth().heightIn(min = 60.dp).padding(start = 16.dp, end = 4.dp, top = 8.dp, bottom = 8.dp), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
      Icon(painterResource(kindIcon(kind)), null, Modifier.size(26.dp), MaterialTheme.colorScheme.primary)
      Column(Modifier.weight(1f).semantics(mergeDescendants = true) {}, Arrangement.spacedBy(2.dp)) {
        Text(stringResource(kindTitle(kind)), style = MaterialTheme.typography.titleSmall)
        val parts = buildList {
          if (draft.count + (draft.summary?.magnets ?: 0) > 1) add(stringResource(R.string.web_links_count, draft.count + (draft.summary?.magnets ?: 0)))
          when (kind) {
            "videoPage", "page" -> add(facts.url.toUri().host ?: facts.url)
            "file", "torrent", "metalink" -> if (draft.isSingle) {
              add(facts.name ?: draft.summary?.names?.firstOrNull().orEmpty())
              if (kind == "file") facts.size?.let { add(Format.bytes(it)) }
            }
          }
        }.filter { it.isNotEmpty() }
        if (parts.isNotEmpty()) Text(parts.joinToString(" · ").keepingUnits(), color = quiet, style = captionStyle, maxLines = 2, overflow = TextOverflow.MiddleEllipsis)
        if (!facts.isConfirmed && facts.problem != null) Text(stringResource(R.string.web_guessed, facts.problem), color = LocalStatusColors.current.warning, style = captionStyle)
      }
      if (draft.choices.size > 1) Box {
        IconButton({ isOpen = true }) { Icon(painterResource(R.drawable.ic_swap), stringResource(R.string.download_as), tint = MaterialTheme.colorScheme.primary) }
        DropdownMenu(isOpen, { isOpen = false }) {
          draft.choices.forEach { choice ->
            MenuItem(kindIcon(choice), stringResource(kindTitle(choice)), isChecked = choice == kind) {
              isOpen = false
              if (choice != kind) haptics.select()
              composer.take(choice)
            }
          }
        }
      }
    }
  }
}

/** The choices for links that aren't video or audio: a file or many, a page's files by kind, or torrents. */
@Composable
internal fun WebChoices(app: AppModel, composer: ComposerModel, modifier: Modifier = Modifier) {
  val draft = composer.web
  val handler = draft.handler ?: return
  val resources = LocalResources.current
  Card(modifier.fillMaxWidth()) {
    Column(Modifier.padding(16.dp), Arrangement.spacedBy(16.dp)) {
      when (handler) {
        "webDownloads" -> FileChoices(draft)
        "pageFiles" -> PageChoices(composer)
        "torrents" -> {
          Text(stringResource(R.string.web_torrents_note), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
          if (draft.count > 1) LinksPreview(draft.summary?.names.orEmpty(), draft.summary?.hidden ?: 0, draft.summary?.last, draft.count)
        }
      }
      if (handler != "torrents") {
        SignInFields(draft)
        val settings by app.settings.state.collectAsStateWithLifecycle()
        val place = draft.place ?: app.settings.downloadLocation
        PlaceRow(app, place, asksLater = draft.place == null && draft.category == null && settings.asksWhereToSave && place is SaveLocation.Folder, sides = 0.dp, hasNote = true, server = true) { draft.place = it }
        ServiceFetchRow(app, draft, place)
        CategoryChoice(app, draft.category) { draft.category = it }
      }
      draft.problem?.let { Note(it, isProblem = true) }
      // Elsewhere the button floats at the end of the page, where it's always seen.
      if (isTinyWindow) MainButton(stringResource(draft.buttonTitle()), R.drawable.ic_download, draft.canAdd, R.drawable.ic_arrow_down, draft.buttonDetail(resources), isOnCard = true, act = composer::addFiles)
    }
  }
}

@Composable
private fun FileChoices(draft: WebDraft) {
  if (draft.kind == "metalink" && draft.isSingle) {
    Text(stringResource(R.string.web_metalink_note), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
    Text(stringResource(R.string.web_metalink_torrent_note), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
    return
  }
  if (!draft.isSingle) return LinksPreview(draft.summary?.names.orEmpty(), draft.summary?.hidden ?: 0, draft.summary?.last, draft.count)
  val field = Modifier.fillMaxWidth()
  Titled(stringResource(R.string.name)) {
    OutlinedTextField(draft.name, { draft.name = it }, field, placeholder = { Text(draft.facts?.name ?: draft.summary?.names?.firstOrNull().orEmpty()) }, singleLine = true)
    if (draft.facts?.canContinue == false) Note(stringResource(R.string.web_cannot_continue), isWarning = true)
  }
  Titled(stringResource(R.string.web_mirrors)) {
    OutlinedTextField(
      draft.mirrors, { draft.mirrors = it }, field, placeholder = { Text(stringResource(R.string.web_mirrors_prompt)) }, maxLines = 4,
      keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, keyboardType = KeyboardType.Uri))
  }
  Titled(stringResource(R.string.web_checksum)) {
    OutlinedTextField(
      draft.checksum, { draft.checksum = it }, field, textStyle = MaterialTheme.typography.bodyMedium.copy(fontFamily = FontFamily.Monospace),
      placeholder = { Text(stringResource(R.string.web_checksum_prompt)) }, maxLines = 3, isError = !draft.isChecksumReadable, keyboardOptions = KeyboardOptions(autoCorrectEnabled = false))
    val kind = draft.checksumKind
    if (kind != null) Note(kind) else if (!draft.isChecksumReadable) Note(stringResource(R.string.web_checksum_unreadable), isWarning = true)
  }
}

@Composable
private fun PageChoices(composer: ComposerModel) {
  val draft = composer.web
  val page = draft.page
  val problem = draft.pageProblem
  when {
    draft.isReadingPage -> Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
      LoadingIndicator(Modifier.size(28.dp))
      Text(stringResource(R.string.web_reading_page), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
    }
    problem != null -> {
      Note(problem.ifEmpty { stringResource(R.string.web_page_no_files) }, isWarning = true)
      TextButton({ composer.take("videoPage") }) { Text(stringResource(R.string.web_look_for_media)) }
    }
    page != null -> {
      PageKinds(page, draft.pageKinds) { draft.pageKinds = it }
      val chosen = draft.pageFiles.map { it.name }
      if (chosen.isNotEmpty()) LinksPreview(if (chosen.size > 5) chosen.take(3) else chosen, if (chosen.size > 5) chosen.size - 4 else 0, chosen.lastOrNull().takeIf { chosen.size > 5 }, chosen.size)
    }
  }
}

/** A heading above a part of a card. */
@Composable
private fun Titled(title: String, content: @Composable () -> Unit) = Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
  Text(title, Modifier.semantics { heading() }, MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.Medium)
  content()
}

/** A list of links or a numbered series written out: the first few names, how many are between, and the last. */
@Composable
internal fun LinksPreview(names: List<String>, hidden: Int, last: String?, count: Int) = Column(Modifier.fillMaxWidth().semantics(mergeDescendants = true) {}, Arrangement.spacedBy(2.dp)) {
  Text(stringResource(R.string.files_count, count), Modifier.semantics { heading() }, MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.Medium)
  val line: @Composable (String) -> Unit = { Text(it, style = captionStyle.copy(fontFamily = FontFamily.Monospace), maxLines = 1, overflow = TextOverflow.MiddleEllipsis) }
  names.forEach { line(it) }
  if (hidden > 0) Text(pluralStringResource(R.plurals.web_and_more, hidden, hidden), color = MaterialTheme.colorScheme.onSurfaceVariant, style = captionStyle)
  last?.let { line(it) }
}

/** The kinds of files a page links to, each with how many there are, to choose which to download. */
@Composable
internal fun PageKinds(page: PageLinks, chosen: Set<String>, choose: (Set<String>) -> Unit) {
  val haptics = LocalHaptics.current
  val resources = LocalResources.current
  Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
    Row(verticalAlignment = Alignment.CenterVertically) {
      Text(stringResource(R.string.web_choose_kinds), Modifier.weight(1f).semantics { heading() }, MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.Medium)
      val isAll = chosen.size == page.kinds.size
      TextButton({
        haptics.select()
        choose(if (isAll) emptySet() else page.kinds.toSet())
      }) { Text(stringResource(if (isAll) R.string.deselect_all else R.string.select_all), style = MaterialTheme.typography.bodyMedium) }
    }
    FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(2.dp)) {
      page.kinds.forEach { kind ->
        val isOn = kind in chosen
        val count = page.links.count { it.kind == kind }
        val title = resources.getString(pageKindTitle(kind))
        FilterChip(
          isOn,
          {
            haptics.select()
            choose(if (isOn) chosen - kind else chosen + kind)
          }, { Text("$title  ${NumberFormat.getIntegerInstance().format(count)}") }, Modifier.semantics { contentDescription = title + ", " + resources.getString(R.string.files_count, count) },
          isOnCard = true)
      }
    }
  }
}

/** A name and password, or cookies and headers copied from a browser, for the site the links are on. */
@Composable
private fun SignInFields(draft: WebDraft) {
  var isOpen by rememberSaveable { mutableStateOf(false) }
  val haptics = LocalHaptics.current
  Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
    Row(
      Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).clickable(onClickLabel = stringResource(R.string.web_sign_in), role = Role.Button) {
        haptics.select()
        isOpen = !isOpen
      }.semantics {
        // So that TalkBack says whether the fields are open.
        if (isOpen) collapse { isOpen = false; true } else expand { isOpen = true; true }
      }.heightIn(min = 48.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically,
    ) {
      Icon(painterResource(R.drawable.ic_key), null, Modifier.size(22.dp), MaterialTheme.colorScheme.onSurfaceVariant)
      Text(stringResource(R.string.web_sign_in), Modifier.weight(1f), MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.Medium)
      Icon(painterResource(if (isOpen) R.drawable.ic_expand_less else R.drawable.ic_expand_more), null, Modifier.size(22.dp), MaterialTheme.colorScheme.onSurfaceVariant)
    }
    if (!isOpen) return@Column
    val field = Modifier.fillMaxWidth()
    OutlinedTextField(draft.user, { draft.user = it }, field, label = { Text(stringResource(R.string.web_user_name)) }, singleLine = true, keyboardOptions = KeyboardOptions(autoCorrectEnabled = false))
    SecretField(stringResource(R.string.web_password), draft.password, "", isEnabled = true, isLast = false, isPassword = true, change = { draft.password = it }) {}
    OutlinedTextField(draft.cookies, { draft.cookies = it }, field, label = { Text(stringResource(R.string.web_cookies)) }, placeholder = { Text(stringResource(R.string.web_cookies_prompt)) }, maxLines = 3, keyboardOptions = KeyboardOptions(autoCorrectEnabled = false))
    OutlinedTextField(
      draft.headers, { draft.headers = it }, field, textStyle = MaterialTheme.typography.bodyMedium.copy(fontFamily = FontFamily.Monospace), label = { Text(stringResource(R.string.web_headers)) },
      placeholder = { Text(stringResource(R.string.web_headers_prompt)) }, maxLines = 4, keyboardOptions = KeyboardOptions(autoCorrectEnabled = false))
    if (draft.unreadableHeaders > 0) Note(stringResource(R.string.web_headers_unreadable), isWarning = true)
    Note(stringResource(R.string.web_sign_in_note, draft.signInHost))
  }
}

/** The category for new web downloads, or what its rules say. */
@Composable
private fun CategoryChoice(app: AppModel, chosen: String?, choose: (String?) -> Unit) {
  val state by app.swirl.categories.state.collectAsStateWithLifecycle()
  val categories = state.settings.categories
  if (categories.isEmpty()) return
  var isOpen by remember { mutableStateOf(false) }
  Box {
    Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).clickable(onClickLabel = stringResource(R.string.web_category), role = Role.Button) { isOpen = true }.heightIn(min = 48.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
      Text(stringResource(R.string.web_category), Modifier.weight(1f), style = MaterialTheme.typography.bodyLarge)
      Text(categories.firstOrNull { it.id == chosen }?.name ?: stringResource(R.string.automatic), color = MaterialTheme.colorScheme.primary, style = MaterialTheme.typography.bodyLarge)
    }
    DropdownMenu(isOpen, { isOpen = false }) {
      MenuItem(null, stringResource(R.string.automatic), isChecked = chosen == null) {
        isOpen = false
        choose(null)
      }
      categories.forEach { category ->
        MenuItem(null, category.name, isChecked = category.id == chosen) {
          isOpen = false
          choose(category.id)
        }
      }
    }
  }
}

/** A page whose linked files wait to be chosen by kind, after it was opened, pasted or shared somewhere else in Swirl. */
@Composable
internal fun PageOfferCard(app: AppModel, offer: PageOffer, modifier: Modifier = Modifier) {
  val scope = rememberCoroutineScope()
  val haptics = LocalHaptics.current
  var kinds by rememberSaveable(offer.page) { mutableStateOf(emptySet<String>()) }
  var problem by remember(offer.page) { mutableStateOf<String?>(null) }
  var isAdding by remember(offer.page) { mutableStateOf(false) }
  val chosen = offer.links.filter { it.kind in kinds }.map { it.name }
  Card(modifier.fillMaxWidth()) {
    Column(Modifier.padding(16.dp), Arrangement.spacedBy(16.dp)) {
      Row(horizontalArrangement = Arrangement.spacedBy(12.dp), verticalAlignment = Alignment.CenterVertically) {
        Icon(painterResource(kindIcon("page")), null, Modifier.size(26.dp), MaterialTheme.colorScheme.primary)
        Column(Modifier.weight(1f).semantics(mergeDescendants = true) {}) {
          Text(stringResource(R.string.web_kind_page), style = MaterialTheme.typography.titleSmall)
          Text(offer.page.toUri().host ?: offer.page, color = MaterialTheme.colorScheme.onSurfaceVariant, style = captionStyle, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
        IconButton({ app.swirl.web.dismissOffer() }) { Icon(painterResource(R.drawable.ic_close), stringResource(R.string.dismiss), tint = MaterialTheme.colorScheme.onSurfaceVariant) }
      }
      PageKinds(PageLinks(offer.links, offer.kinds), kinds) { kinds = it }
      if (chosen.isNotEmpty()) LinksPreview(if (chosen.size > 5) chosen.take(3) else chosen, if (chosen.size > 5) chosen.size - 4 else 0, chosen.lastOrNull().takeIf { chosen.size > 5 }, chosen.size)
      problem?.let { Note(it, isProblem = true) }
      Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
        TextButton({
          app.swirl.web.dismissOffer()
          app.downloadMedia(offer.page)
        }, Modifier.weight(1f, fill = false)) { Text(stringResource(R.string.web_look_for_media)) }
        Spacer(Modifier.weight(1f))
        FilledTonalButton({
          isAdding = true
          scope.launch {
            try {
              app.swirl.web.takeOffer(kinds)
              haptics.success()
            } catch (e: CancellationException) {
              throw e
            } catch (e: Exception) {
              problem = (e as? EngineException)?.message ?: e.localizedMessage
              haptics.failure()
            } finally {
              isAdding = false
            }
          }
        }, enabled = chosen.isNotEmpty() && !isAdding) {
          Icon(painterResource(R.drawable.ic_download), null, Modifier.size(20.dp))
          Text(stringResource(R.string.download), Modifier.padding(start = 8.dp))
        }
      }
    }
  }
}

// Downloads

/**
 * A file from the web among the videos and songs. It's as tall as theirs, with one line of details that leaves out what matters
 * least; touching it opens everything about it.
 */
@Composable
internal fun WebCard(app: AppModel, download: WebDownload, modifier: Modifier, lines: Int) {
  val colors = MaterialTheme.colorScheme
  val status = LocalStatusColors.current
  val store = app.swirl.web
  var hasMenu by remember { mutableStateOf(false) }
  var isRemoving by remember { mutableStateOf(false) }
  var showsDetails by rememberSaveable(download.id) { mutableStateOf(false) }
  var signsIn by rememberSaveable(download.id) { mutableStateOf(false) }
  var replacesLink by rememberSaveable(download.id) { mutableStateOf(false) }
  val shape = if (isMaterial) MaterialTheme.shapes.extraLarge else RoundedCornerShape(22.dp)
  val hasFile = download.state == WebDownload.State.done && (download.path != null || download.cloud != null)
  val askToRemove: () -> Unit = {
    if (hasFile) {
      isRemoving = true
    } else {
      store.remove(download.id)
    }
  }
  val resume: () -> Unit = {
    if (download.state == WebDownload.State.failed) store.retry(download.id) else store.resume(download.id)
  }
  val main = when {
    download.canPause -> SwipeOption(R.drawable.ic_pause, if (isMaterial) colors.primary else status.warning, if (isMaterial) colors.onPrimary else Color.White) { store.pause(download.id) }
    download.state == WebDownload.State.done -> SwipeOption(if (download.cloud == null) R.drawable.ic_folder else R.drawable.ic_cloud, colors.primary, colors.onPrimary) { reveal(app, download) }
    else -> SwipeOption(if (download.state == WebDownload.State.failed) R.drawable.ic_refresh else R.drawable.ic_play, if (isMaterial) colors.primary else status.upload, if (isMaterial) colors.onPrimary else Color.White, resume)
  }
  val open: () -> Unit = { showsDetails = true }
  SwipeRow(main, SwipeOption(R.drawable.ic_close, colors.error, colors.onError, askToRemove), shape, modifier) {
    val touch =
      if (isMaterial) Modifier.clip(shape).background(card).combinedClickable(onClickLabel = stringResource(R.string.web_details), onLongClickLabel = stringResource(R.string.more), onLongClick = { hasMenu = true }, onClick = open)
      else Modifier.touchCard(shape, stringResource(R.string.web_details), stringResource(R.string.more), { hasMenu = true }, open)
    Row(touch.fillMaxWidth().heightIn(min = 108.dp).padding(start = 12.dp, end = 4.dp), verticalAlignment = Alignment.CenterVertically) {
      FileTile(download.name)
      Spacer(Modifier.width(12.dp))
      Column(Modifier.weight(1f), Arrangement.spacedBy(4.dp)) {
        Text(download.name.keepingUnits(), style = if (isMaterial) MaterialTheme.typography.titleSmall else MaterialTheme.typography.labelLarge, minLines = lines, maxLines = lines, overflow = TextOverflow.Ellipsis)
        WebProgress(download)
      }
      Spacer(Modifier.width(4.dp))
      Box {
        WebButtons(app, download, resume, { signsIn = true }, open)
        WebMenu(app, download, hasMenu, hasFile, resume, { signsIn = true }, { replacesLink = true }, open, { isRemoving = true }) { hasMenu = false }
      }
    }
  }
  if (isRemoving) {
    val answers = @Composable {
      TextButton({
        isRemoving = false
        store.remove(download.id, deleteFile = true)
      }) { Text(stringResource(R.string.remove_and_delete_file), color = colors.error) }
      TextButton({
        isRemoving = false
        store.remove(download.id)
      }) { Text(stringResource(R.string.remove_from_list)) }
      TextButton({ isRemoving = false }) { Text(stringResource(R.string.cancel)) }
    }
    AlertDialog(
      { isRemoving = false },
      // One under the other, as the other removals have them: side by side they don't fit in most languages.
      { if (isMaterial) Column(horizontalAlignment = Alignment.End) { answers() } else answers() },
      title = { Text(download.name, maxLines = 2, overflow = TextOverflow.Ellipsis) },
      text = { Text(stringResource(if (download.cloud == null) R.string.web_delete_file_note else R.string.web_delete_cloud_note)) },
    )
  }
  if (showsDetails) WebDetails(app, download.id) { showsDetails = false }
  if (signsIn) SignInSheet(app, download) { signsIn = false }
  if (replacesLink) ReplaceLinkSheet(app, download) { replacesLink = false }
}

/** The bar and a line about how it's going, which have their room in every card, so that the cards are equally tall. */
@Composable
private fun WebProgress(download: WebDownload) {
  val status = LocalStatusColors.current
  val style = if (isMaterial) MaterialTheme.typography.bodySmall.copy(fontFeatureSettings = "tnum") else captionStyle
  val words = download.details(LocalResources.current).map { it.keepingUnits() }
  Column(Modifier.fillMaxWidth().heightIn(min = 40.dp), Arrangement.spacedBy(4.dp)) {
    if (download.state == WebDownload.State.failed) return@Column Text(words.first(), color = MaterialTheme.colorScheme.error, style = style, maxLines = 2, overflow = TextOverflow.Ellipsis)
    val hasBar = download.isRunning || download.state == WebDownload.State.paused || download.state == WebDownload.State.queued && download.received > 0
    val color = when (download.state) {
      WebDownload.State.paused -> status.resting
      WebDownload.State.checking -> status.checking
      else -> status.download
    }
    Box(Modifier.fillMaxWidth().heightIn(min = 12.dp), Alignment.Center) {
      if (hasBar) Bar(if (download.state == WebDownload.State.checking) download.checked ?: 0.0 else download.progress ?: 0.0, color, isMoving = download.isRunning)
    }
    Row(horizontalArrangement = Arrangement.spacedBy(4.dp), verticalAlignment = Alignment.CenterVertically) {
      if (download.warnings.isNotEmpty() || download.problems.isNotEmpty()) Icon(painterResource(R.drawable.ic_warning), null, Modifier.size(14.dp), status.warning)
      else if (download.check == "matched") Icon(painterResource(R.drawable.ic_verify), null, Modifier.size(14.dp), status.checking)
      FittingText(words, Modifier.weight(1f), MaterialTheme.colorScheme.onSurfaceVariant, style)
    }
  }
}

/** A file's kind on the tile videos have their picture on. */
@Composable
private fun FileTile(name: String) = Box(Modifier.size(100.dp, 56.dp).clip(RoundedCornerShape(12.dp)).background(MaterialTheme.colorScheme.surfaceContainerHighest), Alignment.Center) {
  Icon(painterResource(fileIcon(name)), null, Modifier.size(24.dp), MaterialTheme.colorScheme.onSurfaceVariant)
}

/** Shows where a web download is: its folder in the cloud, which only Swirl's browser opens, or its folder on this device, which the engine shows. */
private fun reveal(app: AppModel, download: WebDownload) {
  val cloud = download.cloud
  // Once it's there, the place in the cloud is the file itself.
  if (cloud != null) app.show(if (cloud.path.substringAfterLast('/') == download.name) cloud.copy(path = cloud.path.substringBeforeLast('/', "")) else cloud)
  else app.swirl.web.reveal(download.id)
}

/** What's done most first, and its page below it. */
@Composable
private fun WebButtons(app: AppModel, download: WebDownload, resume: () -> Unit, signIn: () -> Unit, open: () -> Unit) {
  val store = app.swirl.web
  Column(horizontalAlignment = Alignment.CenterHorizontally) {
    when {
      download.state == WebDownload.State.done ->
        Round(if (download.cloud == null) R.drawable.ic_folder else R.drawable.ic_cloud, stringResource(if (download.cloud == null) R.string.show_in_files else R.string.show_in_cloud), isMain = true) { reveal(app, download) }
      download.canPause -> Round(R.drawable.ic_pause, stringResource(R.string.pause), isMain = true) { store.pause(download.id) }
      download.asksForSignIn -> Round(R.drawable.ic_key, stringResource(R.string.web_sign_in), isMain = true, act = signIn)
      download.state == WebDownload.State.failed -> Round(R.drawable.ic_refresh, stringResource(R.string.try_again), isMain = true, act = resume)
      download.state == WebDownload.State.paused -> Round(R.drawable.ic_arrow_down, stringResource(R.string.resume), isMain = true, act = resume)
      else -> Round(R.drawable.ic_pause, stringResource(R.string.pause), isMain = true, isOn = false) {}
    }
    Round(R.drawable.ic_info, stringResource(R.string.web_details), act = open)
  }
}

@Composable
private fun Round(icon: Int, title: String, isMain: Boolean = false, isOn: Boolean = true, act: () -> Unit) {
  val haptics = LocalHaptics.current
  val colors = MaterialTheme.colorScheme
  IconButton({ haptics.select(); act() }, Modifier.size(48.dp), enabled = isOn) {
    Box(Modifier.size(36.dp).background(if (isMain) colors.primary.copy(alpha = if (isOn) 1f else 0.35f) else colors.primary.copy(alpha = 0.14f), RoundedCornerShape(18.dp)), Alignment.Center) {
      Icon(painterResource(icon), title, Modifier.size(20.dp), if (isMain) colors.onPrimary else colors.primary)
    }
  }
}

@Composable
private fun WebMenu(
  app: AppModel, download: WebDownload, isOpen: Boolean, hasFile: Boolean, resume: () -> Unit, signIn: () -> Unit, replaceLink: () -> Unit, open: () -> Unit,
  removeWithFile: () -> Unit, close: () -> Unit,
) {
  val context = LocalContext.current
  val store = app.swirl.web
  // A server's file is on the server: this phone can't hand it to another app.
  val shownServer by app.swirl.remote.chosen.collectAsStateWithLifecycle()
  val file = download.path?.let(::File)?.takeIf { download.state == WebDownload.State.done && download.cloud == null && shownServer == null }
  DropdownMenu(isOpen, close) {
    @Composable
    fun item(icon: Int, title: String, isDangerous: Boolean = false, act: () -> Unit) = MenuItem(icon, title, isDangerous = isDangerous) {
      close()
      act()
    }
    if (file != null) {
      item(R.drawable.ic_open_in_new, stringResource(R.string.open_with)) { Folders.openWith(context, file) }
      item(R.drawable.ic_share, stringResource(R.string.share)) { Folders.share(context, listOf(file)) }
    }
    if (download.state == WebDownload.State.done) item(if (download.cloud == null) R.drawable.ic_folder else R.drawable.ic_cloud, stringResource(if (download.cloud == null) R.string.show_in_files else R.string.show_in_cloud)) { reveal(app, download) }
    if (download.canPause) item(R.drawable.ic_pause, stringResource(R.string.pause)) { store.pause(download.id) }
    if (download.canResume) item(if (download.state == WebDownload.State.failed) R.drawable.ic_refresh else R.drawable.ic_play, stringResource(if (download.state == WebDownload.State.failed) R.string.try_again else R.string.resume), act = resume)
    if (download.state != WebDownload.State.queued && download.state != WebDownload.State.done) item(R.drawable.ic_sync, stringResource(R.string.web_start_over)) { store.startOver(download.id) }
    if (download.asksForSignIn || download.hasSignIn) item(R.drawable.ic_key, stringResource(R.string.web_sign_in_more), act = signIn)
    // A new address for the same file, such as after the link expired.
    if (download.state != WebDownload.State.done && download.state != WebDownload.State.checking) item(R.drawable.ic_add_link, stringResource(R.string.web_replace_link), act = replaceLink)
    // Their order in the queue decides which go first.
    if (download.state != WebDownload.State.done) {
      item(R.drawable.ic_double_up, stringResource(R.string.move_to_top)) { store.move(download.id, 0) }
      item(R.drawable.ic_double_down, stringResource(R.string.move_to_bottom)) { store.move(download.id, Int.MAX_VALUE) }
    }
    item(R.drawable.ic_info, stringResource(R.string.web_details), act = open)
    HorizontalDivider()
    item(R.drawable.ic_link, stringResource(R.string.copy_link)) { app.copy(download.url) }
    if (download.url.startsWith("http", true)) item(R.drawable.ic_web, stringResource(R.string.open_in_browser)) { Folders.start(context, Intent(Intent.ACTION_VIEW, download.url.toUri())) }
    HorizontalDivider()
    item(R.drawable.ic_close, stringResource(R.string.remove_from_list), isDangerous = true) { store.remove(download.id) }
    if (hasFile) item(R.drawable.ic_delete, stringResource(R.string.remove_and_delete_file), isDangerous = true, act = removeWithFile)
  }
}

/** Everything about one web download: its connections with their speeds, the mirrors, the check, what the server said proves the file is the same, its sign-in, and whether Android goes on with it while Swirl is closed. */
@Composable
private fun WebDetails(app: AppModel, id: String, dismiss: () -> Unit) {
  val state by app.swirl.web.state.collectAsStateWithLifecycle()
  val download = state.downloads.firstOrNull { it.id == id }
  if (download == null) {
    // It was removed meanwhile.
    LaunchedEffect(id) { dismiss() }
    return
  }
  val resources = LocalResources.current
  val scope = rememberCoroutineScope()
  val haptics = LocalHaptics.current
  val quiet = MaterialTheme.colorScheme.onSurfaceVariant
  val warning = LocalStatusColors.current.warning
  var mirror by rememberSaveable { mutableStateOf("") }
  var checksum by rememberSaveable { mutableStateOf("") }
  var problem by remember { mutableStateOf<String?>(null) }
  var signsIn by remember { mutableStateOf(false) }
  val categories by app.swirl.categories.state.collectAsStateWithLifecycle()
  val shownServer by app.swirl.remote.chosen.collectAsStateWithLifecycle()
  val dates = DateFormat.getDateTimeInstance(DateFormat.MEDIUM, DateFormat.SHORT)
  fun act(work: suspend () -> Unit, done: () -> Unit) = scope.launch {
    try {
      work()
      done()
      problem = null
      haptics.success()
    } catch (e: CancellationException) {
      throw e
    } catch (e: Exception) {
      problem = (e as? EngineException)?.message ?: e.localizedMessage
      haptics.failure()
    }
  }
  Sheet(stringResource(R.string.web_details), dismiss) {
    SelectionContainer { Text(download.name, style = MaterialTheme.typography.titleMedium) }
    Text(download.details(resources).first(), color = if (download.state == WebDownload.State.failed) MaterialTheme.colorScheme.error else quiet, style = MaterialTheme.typography.bodyMedium)
    download.reason?.let { Text(it, color = quiet, style = MaterialTheme.typography.bodyMedium) }
    download.warnings.forEach { Note(it, isWarning = true) }
    SelectionContainer { Text(download.url, color = quiet, style = captionStyle, maxLines = 4, overflow = TextOverflow.Ellipsis) }

    Part(stringResource(R.string.connections)) {
      if (download.lanes.isEmpty()) Text(stringResource(R.string.web_no_connections), color = quiet, style = MaterialTheme.typography.bodyMedium)
      download.lanes.forEach { lane ->
        ValueRow(listOfNotNull(lane.host, lane.transport?.let(::transportName)).joinToString(" · "), Format.rate(lane.speed), Format.bytes(lane.position) + " – " + (lane.end?.let(Format::bytes) ?: "…"))
      }
    }

    Part(stringResource(R.string.speed_limits), stringResource(R.string.web_speed_limit_note)) { SpeedLimit(app, download) }

    Part(stringResource(R.string.web_mirrors), stringResource(R.string.web_mirror_note)) {
      download.sources.forEach { source ->
        val parts = buildList {
          add(resources.getString(R.string.web_connections_count, source.connections))
          if (source.speed >= 1) add(Format.rate(source.speed))
          if (source.received > 0) add(Format.bytes(source.received))
          if (source.errors > 0) add(resources.getString(R.string.web_errors_count, source.errors))
        }
        ValueRow(source.host, stringResource(sourceState(source.state)), parts.joinToString(" · "))
        source.problem?.let { Text(it, color = warning, style = captionStyle) }
      }
      Field(mirror, { mirror = it }, stringResource(R.string.web_mirror_prompt), stringResource(R.string.web_add_mirror), KeyboardType.Uri) {
        act({ app.swirl.web.addMirror(download.id, mirror.trim()) }) { mirror = "" }
      }
    }

    Part(stringResource(R.string.web_check)) {
      Text(
        when {
          download.state == WebDownload.State.checking -> resources.getString(R.string.checking_percent, Format.percent(download.checked ?: 0.0))
          download.checkMessage != null -> download.checkMessage
          else -> resources.getString(R.string.web_checked_when_complete)
        }, style = MaterialTheme.typography.bodyMedium)
      Field(checksum, { checksum = it }, stringResource(R.string.web_checksum_prompt), stringResource(R.string.web_add_checksum)) {
        act({ app.swirl.web.addChecksum(download.id, checksum.trim()) }) { checksum = "" }
      }
    }

    Part(stringResource(R.string.server)) {
      download.type?.let { ValueRow(stringResource(R.string.web_type), it, null) }
      Text(stringResource(if (download.canContinue) R.string.web_can_continue else R.string.web_cannot_continue), color = quiet, style = MaterialTheme.typography.bodyMedium)
      download.sources.forEach { source ->
        source.etag?.let { ValueRow("ETag", it, source.host) }
        source.lastModified?.let { ValueRow(stringResource(R.string.web_last_modified), dates.format(Date((it * 1000).toLong())), source.host) }
      }
    }

    // A server's download goes on there, whatever this phone does.
    if (shownServer == null) Part(stringResource(R.string.web_while_closed)) {
      val usesJob = WebDownloadRules.usesJob(Build.VERSION.SDK_INT)
      Text(
        stringResource(
          when {
            !usesJob -> R.string.web_job_service
            WebDownloadRules.covers(download) || download.state == WebDownload.State.done -> R.string.web_job_runs
            else -> R.string.web_job_unknown_size
          }), color = quiet, style = MaterialTheme.typography.bodyMedium)
    }

    Part(stringResource(R.string.web_sign_in)) {
      Text(stringResource(if (download.hasSignIn) R.string.web_sign_in_saved else R.string.none), color = quiet, style = MaterialTheme.typography.bodyMedium)
      TextButton({ signsIn = true }) { Text(stringResource(if (download.hasSignIn) R.string.web_change else R.string.web_sign_in_more)) }
    }

    Part(stringResource(R.string.web_saved_to)) {
      Text(download.place ?: download.path?.let { File(it).parent } ?: "", style = MaterialTheme.typography.bodyMedium)
      categories.settings.category(download.category)?.let { ValueRow(stringResource(R.string.web_category), it.name, null) }
      ValueRow(stringResource(R.string.web_added), dates.format(Date((download.added * 1000).toLong())), null)
      download.finished?.let { ValueRow(stringResource(R.string.completed), dates.format(Date((it * 1000).toLong())), null) }
      download.results.forEach { Text(it, style = MaterialTheme.typography.bodyMedium) }
      download.problems.forEach { Note(it, isWarning = true) }
    }
    problem?.let { Note(it, isProblem = true) }
  }
  if (signsIn) SignInSheet(app, download) { signsIn = false }
}

/** A titled part of the details. */
@Composable
private fun Part(title: String, footer: String? = null, content: @Composable () -> Unit) = Column(Modifier.fillMaxWidth().padding(top = 8.dp), Arrangement.spacedBy(8.dp)) {
  Text(title, Modifier.semantics { heading() }, MaterialTheme.colorScheme.primary, style = MaterialTheme.typography.titleSmall)
  content()
  footer?.let { Text(it, color = MaterialTheme.colorScheme.onSurfaceVariant, style = captionStyle) }
}

/**
 * A speed limit of its own, besides the limits for everything, in kilobytes per second as a transfer's. A server takes it from a device
 * that may control its downloads, and shows it to every other one without letting it change.
 */
@Composable
private fun SpeedLimit(app: AppModel, download: WebDownload) {
  val store = app.swirl.web
  val limit = download.speedLimit
  CompositionLocalProvider(LocalMayChange provides (shownRight(app) >= RemoteRight.control)) {
    Group {
      row { SwitchRow(stringResource(R.string.limit_download), limit != null) { store.setSpeedLimit(download.id, if (it) 1_000 * 1024 else null) } }
      if (limit != null) row {
        val kilobytes = (limit / 1024).coerceIn(1, 1_000_000).toInt()
        val title = stringResource(R.string.download_limit)
        if (isMaterial) StepperRow(title, kilobytes, 1..1_000_000, 100, stringResource(R.string.kbps_unit)) { store.setSpeedLimit(download.id, it * 1024) }
        else SpeedLimitLine(title, kilobytes, 20.dp) { store.setSpeedLimit(download.id, it * 1024) }
      }
    }
  }
}

/** A name with its value, and a line below it. */
@Composable
private fun ValueRow(title: String, value: String, detail: String?) = Row(Modifier.fillMaxWidth().semantics(mergeDescendants = true) {}, Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
  Column(Modifier.weight(1f)) {
    Text(title, style = MaterialTheme.typography.bodyMedium, maxLines = 2, overflow = TextOverflow.Ellipsis)
    detail?.let { Text(it, color = MaterialTheme.colorScheme.onSurfaceVariant, style = captionStyle.copy(fontFeatureSettings = "tnum")) }
  }
  Text(value, color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium.copy(fontFeatureSettings = "tnum"), maxLines = 2, overflow = TextOverflow.MiddleEllipsis)
}

/** A field with a button that adds what's in it. */
@Composable
private fun Field(value: String, change: (String) -> Unit, hint: String, action: String, keyboard: KeyboardType = KeyboardType.Text, add: () -> Unit) =
  Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
    OutlinedTextField(value, change, Modifier.weight(1f), placeholder = { Text(hint) }, singleLine = true, keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, keyboardType = keyboard))
    FilledTonalButton(add, enabled = value.isNotBlank()) { Text(action) }
  }

/** A name and password, cookies or headers for a download that's in the list already. One that waited for them goes on. */
@Composable
private fun SignInSheet(app: AppModel, download: WebDownload, dismiss: () -> Unit) {
  val haptics = LocalHaptics.current
  val draft = remember(download.id) { WebDraft() }
  Sheet(stringResource(R.string.web_sign_in), dismiss, bottom = {
    MainButton(stringResource(R.string.save), R.drawable.ic_lock, draft.user.isNotBlank() || draft.password.isNotEmpty() || draft.cookies.isNotBlank() || draft.headerMap.isNotEmpty()) {
      app.swirl.web.setSignIn(download.id, draft.user.trim().ifEmpty { null }, draft.password.ifEmpty { null }, draft.cookies.trim().ifEmpty { null }, draft.headerMap)
      haptics.success()
      dismiss()
    }
  }) {
    if (download.asksForSignIn) download.error?.let { Note(it, isWarning = true) }
    val field = Modifier.fillMaxWidth()
    OutlinedTextField(draft.user, { draft.user = it }, field, label = { Text(stringResource(R.string.web_user_name)) }, singleLine = true, keyboardOptions = KeyboardOptions(autoCorrectEnabled = false))
    SecretField(stringResource(R.string.web_password), draft.password, "", isEnabled = true, isLast = false, isPassword = true, change = { draft.password = it }) {}
    OutlinedTextField(draft.cookies, { draft.cookies = it }, field, label = { Text(stringResource(R.string.web_cookies)) }, placeholder = { Text(stringResource(R.string.web_cookies_prompt)) }, maxLines = 3, keyboardOptions = KeyboardOptions(autoCorrectEnabled = false))
    OutlinedTextField(
      draft.headers, { draft.headers = it }, field, textStyle = MaterialTheme.typography.bodyMedium.copy(fontFamily = FontFamily.Monospace), label = { Text(stringResource(R.string.web_headers)) },
      placeholder = { Text(stringResource(R.string.web_headers_prompt)) }, maxLines = 4, keyboardOptions = KeyboardOptions(autoCorrectEnabled = false))
    Note(stringResource(R.string.web_sign_in_note, download.url.toUri().host.orEmpty()))
    if (download.hasSignIn) TextButton({
      app.swirl.web.setSignIn(download.id, null, null)
      haptics.success()
      dismiss()
    }) { Text(stringResource(R.string.web_remove_sign_in), color = MaterialTheme.colorScheme.error) }
  }
}

private fun sourceState(state: String) = when (state) {
  "inUse" -> R.string.web_source_in_use
  "waiting" -> R.string.web_source_waiting
  "dropped" -> R.string.web_source_dropped
  else -> R.string.web_source_unused
}

/** "HTTP/2" for what the engine calls "h2". */
private fun transportName(name: String) = when (name.lowercase()) {
  "h3" -> "HTTP/3"
  "h2" -> "HTTP/2"
  else -> name.uppercase()
}

/** The links in the sheet for magnet links that go to the web: Downloads finds out what they are. */
@Composable
internal fun WebLinksNotice(app: AppModel, text: String, dismiss: () -> Unit) {
  if (!Regex("(?i)\\b(https?|ftps?|sftp)://").containsMatchIn(text)) return
  Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
    Note(stringResource(R.string.web_links_notice))
    TextButton({
      app.downloadLinks(text)
      dismiss()
    }) { Text(stringResource(R.string.web_open_in_downloads)) }
  }
}
