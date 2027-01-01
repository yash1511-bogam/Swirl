package app.bitrig.swirl.ui.media

import android.content.Context
import android.content.Intent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.animateContentSize
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.ButtonGroupDefaults
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextField
import androidx.compose.material3.TextFieldDefaults
import androidx.compose.material3.ToggleButton
import androidx.compose.material3.ToggleButtonDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalResources
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.core.net.toUri
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewmodel.compose.viewModel
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.AudioFormat
import app.bitrig.swirl.engine.MediaInfo
import app.bitrig.swirl.engine.MediaItem
import app.bitrig.swirl.engine.MediaKind
import app.bitrig.swirl.engine.MediaOptions
import app.bitrig.swirl.engine.VideoFormat
import app.bitrig.swirl.engine.WebDownload
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.feel.SwipeOption
import app.bitrig.swirl.feel.SwipeRow
import app.bitrig.swirl.player.PlayRequest
import app.bitrig.swirl.player.PlayerActivity
import app.bitrig.swirl.store.SaveLocation
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.system.keepingUnits
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.add.MainButton
import app.bitrig.swirl.ui.add.Note
import app.bitrig.swirl.ui.add.PlaceRow
import app.bitrig.swirl.ui.add.roomAround
import app.bitrig.swirl.ui.parts.ActionIcon
import app.bitrig.swirl.ui.parts.DropdownMenu
import app.bitrig.swirl.ui.parts.DropdownMenuItem
import app.bitrig.swirl.ui.parts.Empty
import app.bitrig.swirl.ui.parts.FilledIconButton
import app.bitrig.swirl.ui.parts.FilledTonalButton
import app.bitrig.swirl.ui.parts.FilterChip
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.IconButton
import app.bitrig.swirl.ui.parts.LoadingIndicator
import app.bitrig.swirl.ui.parts.PageFrame
import app.bitrig.swirl.ui.parts.SearchField
import app.bitrig.swirl.ui.parts.SwitchRow
import app.bitrig.swirl.ui.parts.canvas
import app.bitrig.swirl.ui.parts.card
import app.bitrig.swirl.ui.parts.detail
import app.bitrig.swirl.ui.parts.hasLargeText
import app.bitrig.swirl.ui.parts.name
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.parts.readableWidth
import app.bitrig.swirl.ui.parts.titleLines
import app.bitrig.swirl.ui.shell.LocalSides
import app.bitrig.swirl.ui.shell.SidePage
import app.bitrig.swirl.ui.shell.Split
import app.bitrig.swirl.ui.shell.sideTop
import app.bitrig.swirl.ui.theme.LocalStatusColors
import app.bitrig.swirl.ui.theme.isMaterial
import app.bitrig.swirl.ui.theme.isTinyWindow
import java.io.File

/** Downloads from the web: a place to paste links, with everything downloaded so far below it, videos and songs and files together. */
@Composable
fun MediaPage(app: AppModel) {
  val items by app.swirl.media.items.collectAsStateWithLifecycle()
  val web by app.swirl.web.state.collectAsStateWithLifecycle()
  val composer = viewModel<ComposerModel>()
  var query by rememberSaveable { mutableStateOf<String?>(null) }
  var filter by rememberSaveable { mutableStateOf(DownloadsFilter.all) }
  LaunchedEffect(app.mediaRequest) { composer.start(app) }
  if (!isMaterial) return AppleMedia(app, items, web, composer, query.orEmpty(), filter, { filter = it }) { query = it }
  val shown = DownloadEntry.list(items, web.downloads, filter, query.orEmpty())
  val isWelcoming = items.isEmpty() && web.downloads.isEmpty()
  val hasFinished = filter != DownloadsFilter.files && items.any { it.state == MediaItem.State.finished } || filter != DownloadsFilter.media && web.downloads.any { it.state == WebDownload.State.done }

  // On both sides of a fold, what's wanted is on the first one, and what's there on the second.
  val fold = LocalSides.current
  val list = rememberLazyListState()
  val welcome = @Composable { place: Modifier -> Empty(stringResource(R.string.downloads_title), stringResource(R.string.downloads_detail), place, R.drawable.ic_download) }
  val downloads: LazyListScope.(Int) -> Unit = { lines ->
    item("title") { DownloadsHeader(app, filter, hasFinished, { filter = it }, Modifier.readable()) }
    query?.let { text -> item("search") { SearchField(text, { query = it }, stringResource(R.string.search), Modifier.readable()) { query = null } } }
    if (shown.isEmpty()) item("none") {
      if (query.isNullOrBlank()) Empty(stringResource(R.string.web_no_downloads), stringResource(R.string.web_none_of_kind), icon = R.drawable.ic_download)
      else Empty(stringResource(R.string.no_results), stringResource(R.string.no_results_detail, query.orEmpty()), icon = R.drawable.ic_search)
    }
    items(shown, { it.key }) { entry ->
      when (entry) {
        is DownloadEntry.Media -> MediaCard(app, entry.item, Modifier.readable().animateItem(), lines)
        is DownloadEntry.Web -> WebCard(app, entry.download, Modifier.readable().animateItem(), lines)
      }
    }
  }

  Split({
    SidePage { padding ->
      if (isWelcoming) Box(Modifier.fillMaxSize().padding(padding).verticalScroll(rememberScrollState()), Alignment.Center) { welcome(Modifier) }
      else MediaList(list, padding, sideTop, shown.map { it.title }, Arrangement.spacedBy(8.dp)) { downloads(it) }
    }
  }) {
    PageFrame(
      stringResource(R.string.downloads),
      actions = { if (!isWelcoming) ActionIcon(R.drawable.ic_search, stringResource(R.string.search)) { query = if (query == null) "" else null } },
    ) { padding ->
      // With nothing else on the page, what's there is in the middle.
      val isAlone = isWelcoming && !composer.isComposing && web.pageOffer == null && fold == null
      MediaList(if (fold == null) list else rememberLazyListState(), padding, 0.dp, shown.map { it.title }, Arrangement.spacedBy(8.dp, if (isAlone) Alignment.CenterVertically else Alignment.Top)) { lines ->
        if (isAlone) item("welcome") { welcome(Modifier.animateItem()) }
        web.pageOffer?.let { offer -> item("offer") { PageOfferCard(app, offer, Modifier.readable().animateItem()) } }
        item("composer") { Composer(app, composer, isWelcoming || fold != null, Modifier.readable()) }
        if (!isWelcoming && fold == null) downloads(lines)
      }
    }
  }
}

/** @param content What's in it, with how many lines every title gets. */
@Composable
private fun MediaList(list: LazyListState, padding: PaddingValues, top: Dp, titles: List<String>, spacing: Arrangement.Vertical, content: LazyListScope.(Int) -> Unit) = BoxWithConstraints {
  // Every card has room for as many lines as the longest title needs, beside its picture and two buttons.
  val room = (maxWidth - 32.dp).coerceAtMost(readableWidth) - 252.dp
  val lines = titleLines(titles.map { it.keepingUnits() }, MaterialTheme.typography.titleSmall, room, if (hasLargeText) 4 else 2)
  LazyColumn(Modifier.fillMaxSize(), list, roomAround(padding, padding.calculateTopPadding() + top), verticalArrangement = spacing, horizontalAlignment = Alignment.CenterHorizontally) { content(lines) }
}

internal fun List<MediaItem>.matching(query: String) = query.trim().let { words -> filter { it.title.contains(words, true) || it.author?.contains(words, true) == true } }

@Composable
private fun Composer(app: AppModel, composer: ComposerModel, isWelcoming: Boolean, modifier: Modifier) {
  val context = LocalContext.current
  val focus = remember { FocusRequester() }
  val manager = LocalFocusManager.current
  var handled by rememberSaveable { mutableIntStateOf(0) }
  LaunchedEffect(app.mediaRequest) {
    if (app.mediaRequest > handled && app.asksForLink && composer.links.isEmpty()) focus.requestFocus()
    handled = app.mediaRequest
  }
  fun go() {
    manager.clearFocus()
    if (!composer.isMedia && !composer.web.isInspecting) composer.addFiles() else if (composer.info == null || composer.isLooking || composer.web.isInspecting) composer.lookUp() else composer.download()
  }
  Column(modifier.animateContentSize(), Arrangement.spacedBy(12.dp)) {
    TextField(
      composer.text, composer::type, Modifier.fillMaxWidth().focusRequester(focus), placeholder = { Text(stringResource(R.string.paste_links)) }, maxLines = 5,
      shape = MaterialTheme.shapes.extraLarge, leadingIcon = { Icon(painterResource(R.drawable.ic_link), null) },
      trailingIcon = {
        Row(Modifier.padding(end = 8.dp), verticalAlignment = Alignment.CenterVertically) {
          if (composer.text.isEmpty()) FilledTonalButton({ composer.paste(context) }) { Text(stringResource(R.string.paste)) }
          else {
            IconButton(composer::clear) { Icon(painterResource(R.drawable.ic_cancel), stringResource(R.string.clear)) }
            if (composer.isLooking || composer.web.isInspecting) LoadingIndicator(Modifier.size(40.dp))
            else if (composer.isMedia && composer.info == null) FilledIconButton(::go) { Icon(painterResource(R.drawable.ic_arrow_forward), stringResource(R.string.continue_button)) }
          }
        }
      },
      keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri, imeAction = ImeAction.Go), keyboardActions = KeyboardActions(onGo = { go() }),
      colors = TextFieldDefaults.colors(focusedContainerColor = card, unfocusedContainerColor = card, focusedIndicatorColor = Color.Transparent, unfocusedIndicatorColor = Color.Transparent))

    composer.note?.let { Note(stringResource(it.text), isWarning = it.isProblem) }
    if (composer.web.facts != null) KindRow(composer)
    val info = composer.info
    if (!composer.isMedia) WebChoices(app, composer)
    else if (composer.links.size > 1 || info != null) Choices(app, composer, info)
    else {
      val problem = composer.links.firstOrNull()?.problem
      when {
        problem != null -> Note(problem, isWarning = true)
        composer.isLooking || composer.web.isInspecting -> Quiet(stringResource(R.string.looking_up))
        isWelcoming && composer.note == null ->
          Quiet(stringResource(R.string.media_hint_several) + "\n" + stringResource(R.string.downloads_hint_series) + "\n" + stringResource(R.string.media_hint_sites))
      }
    }
  }
}

@Composable
private fun Quiet(text: String) =
  Text(text, Modifier.fillMaxWidth().padding(horizontal = 24.dp, vertical = 8.dp), MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.Center, style = MaterialTheme.typography.bodyMedium)

/** Format, quality and place for what the links lead to. */
@Composable
private fun Choices(app: AppModel, composer: ComposerModel, info: MediaInfo?) {
  val resources = LocalResources.current
  val options = composer.options
  Column(Modifier.fillMaxWidth().clip(MaterialTheme.shapes.extraLarge).background(card).padding(16.dp), Arrangement.spacedBy(16.dp)) {
    if (composer.links.size > 1) LinkList(composer)
    else if (info != null) Row(horizontalArrangement = Arrangement.spacedBy(12.dp), verticalAlignment = Alignment.CenterVertically) {
      Thumbnail(info.thumbnail, null, !info.hasVideo, 128.dp)
      Column(Modifier.weight(1f)) {
        Text(info.title, style = MaterialTheme.typography.titleMedium, maxLines = 3, overflow = TextOverflow.Ellipsis)
        Text(info.detail(resources), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
      }
    }
    if (info == null) return@Column
    if (info.hasVideo) KindPicker(options.kind) { composer.options = options.copy(kind = it) }
    if (options.kind == MediaKind.video) {
      ChoiceChips(stringResource(R.string.format), VideoFormat.entries, options.videoFormat, { it.name(resources) }) { composer.options = options.copy(videoFormat = it) }
      ChoiceChips(
        stringResource(R.string.quality), listOf(null) + info.choices.map { it.height }, options.maxHeight,
        { height -> if (height == null) resources.getString(R.string.best) else info.choices.firstOrNull { it.height == height }?.title ?: "${height}p" }) { composer.options = options.copy(maxHeight = it) }
      if (options.videoFormat == VideoFormat.mp4 && info.entries.isEmpty() && !info.isCompatible(options.maxHeight)) {
        Group { row { SwitchRow(stringResource(R.string.convert), options.convertsForQuickTime, stringResource(R.string.convert_detail)) { composer.options = options.copy(convertsForQuickTime = it) } } }
      }
    } else {
      ChoiceChips(stringResource(R.string.format), AudioFormat.entries, options.audioFormat, { it.name(resources) }) { composer.options = options.copy(audioFormat = it) }
      AnimatedVisibility(options.audioFormat.hasBitrate) {
        ChoiceChips(
          stringResource(R.string.quality), listOf(null) + MediaOptions.bitrates, options.audioBitrate,
          { rate -> if (rate == null) resources.getString(R.string.best) else resources.getString(R.string.kbps, rate) }) { composer.options = options.copy(audioBitrate = it) }
      }
    }
    val settings by app.settings.state.collectAsStateWithLifecycle()
    val place = composer.place ?: app.settings.downloadLocation
    Column(Modifier.clip(MaterialTheme.shapes.largeIncreased).background(MaterialTheme.colorScheme.surfaceContainer)) {
      PlaceRow(app, place, asksLater = composer.place == null && settings.asksWhereToSave && place is SaveLocation.Folder, server = true) { composer.place = it }
    }
    // Elsewhere the button floats at the end of the page, where it's always seen.
    if (!isTinyWindow) return@Column
    composer.size(info)?.let { Text(stringResource(R.string.about_size, Format.bytes(it)), Modifier.align(Alignment.CenterHorizontally), MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium) }
    MainButton(stringResource(if (composer.ready.size == 1 && info.entries.isEmpty()) R.string.download_file else R.string.download_all), R.drawable.ic_download, !composer.isLooking, act = composer::download)
  }
}

@Composable
private fun KindPicker(chosen: MediaKind, choose: (MediaKind) -> Unit) {
  val haptics = LocalHaptics.current
  Row(horizontalArrangement = Arrangement.spacedBy(ButtonGroupDefaults.ConnectedSpaceBetween)) {
    MediaKind.entries.forEach { kind ->
      ToggleButton(
        chosen == kind,
        {
          if (chosen != kind) haptics.select()
          choose(kind)
        }, Modifier.weight(1f),
        shapes = if (kind == MediaKind.video) ButtonGroupDefaults.connectedLeadingButtonShapes() else ButtonGroupDefaults.connectedTrailingButtonShapes(),
        colors = ToggleButtonDefaults.colors(containerColor = canvas),
      ) {
        Icon(painterResource(if (kind == MediaKind.video) R.drawable.ic_movie else R.drawable.ic_music), null, Modifier.size(20.dp))
        Text(stringResource(if (kind == MediaKind.video) R.string.video else R.string.audio), Modifier.padding(start = 8.dp))
      }
    }
  }
}

/** Every choice at once, so none has to be looked for in a menu. */
@Composable
private fun <T> ChoiceChips(title: String, choices: List<T>, chosen: T, name: (T) -> String, choose: (T) -> Unit) {
  val haptics = LocalHaptics.current
  Column {
    Text(title, Modifier.semantics { heading() }, MaterialTheme.colorScheme.primary, style = MaterialTheme.typography.titleSmall)
    FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
      choices.forEach { choice -> FilterChip(
        choice == chosen,
        {
          if (choice != chosen) haptics.select()
          choose(choice)
        }, { Text(name(choice)) }, shape = if (choice == chosen) CircleShape else MaterialTheme.shapes.medium) }
    }
  }
}

@Composable
private fun ColumnScope.LinkList(composer: ComposerModel) {
  val resources = LocalResources.current
  val failures = composer.links.count { it.problem != null }
  Column {
    Text(pluralStringResource(R.plurals.links_count, composer.links.size, composer.links.size), style = MaterialTheme.typography.titleMedium)
    Text(
      when {
        composer.isLooking -> pluralStringResource(R.plurals.links_checked, composer.links.size, composer.links.count { !it.isLooking }, composer.links.size)
        failures > 0 -> pluralStringResource(R.plurals.links_failed, failures, failures)
        else -> stringResource(R.string.links_ready)
      }, color = if (failures > 0 && !composer.isLooking) LocalStatusColors.current.warning else MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
  }
  Column(Modifier.align(Alignment.Start)) {
    composer.links.forEach { entry ->
      Row(Modifier.padding(vertical = 4.dp), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
        Box(Modifier.size(64.dp, 36.dp), Alignment.Center) {
          if (entry.isLooking) LoadingIndicator(Modifier.size(32.dp))
          else if (entry.info != null) Thumbnail(entry.info.thumbnail, null, !entry.info.hasVideo, 64.dp)
          else Icon(painterResource(R.drawable.ic_warning), null, tint = LocalStatusColors.current.warning)
        }
        Column(Modifier.weight(1f)) {
          Text(entry.info?.title ?: entry.label, style = MaterialTheme.typography.bodyMedium, maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
          Text(
            entry.problem ?: entry.info?.detail(resources) ?: stringResource(R.string.looking_up), color = if (entry.problem != null) LocalStatusColors.current.warning else MaterialTheme.colorScheme.onSurfaceVariant,
            style = MaterialTheme.typography.bodySmall, maxLines = 3, overflow = TextOverflow.Ellipsis)
        }
        if (entry.problem != null) IconButton({ composer.retry(entry.link) }) { Icon(painterResource(R.drawable.ic_refresh), stringResource(R.string.try_again)) }
        IconButton({ composer.remove(entry.link) }) { Icon(painterResource(R.drawable.ic_cancel), stringResource(R.string.remove_link), tint = MaterialTheme.colorScheme.outline) }
      }
    }
  }
}

/** Plays it, in Swirl or in the person's own player once it's finished and on this device. */
fun play(context: Context, item: MediaItem) = PlayerActivity.open(context, PlayRequest.media(item.id, item.title))

@Composable
private fun MediaCard(app: AppModel, item: MediaItem, modifier: Modifier, lines: Int) {
  val context = LocalContext.current
  val store = app.swirl.media
  val colors = MaterialTheme.colorScheme
  var hasMenu by remember { mutableStateOf(false) }
  val canPlay = item.canPlay
  val resume: () -> Unit = {
    if (item.state == MediaItem.State.failed) store.retry(item.id) else store.resume(item.id)
  }
  val main = when {
    item.isActive -> SwipeOption(R.drawable.ic_pause, colors.primary, colors.onPrimary) { store.pause(item.id) }
    item.state == MediaItem.State.finished -> SwipeOption(R.drawable.ic_play, colors.primary, colors.onPrimary) { play(context, item) }
    else -> SwipeOption(if (item.state == MediaItem.State.failed) R.drawable.ic_refresh else R.drawable.ic_play, colors.primary, colors.onPrimary, resume)
  }
  SwipeRow(main, SwipeOption(R.drawable.ic_close, colors.error, colors.onError) { app.requestRemoval(item) }, MaterialTheme.shapes.extraLarge, modifier) {
    Row(
      Modifier.fillMaxWidth().clip(MaterialTheme.shapes.extraLarge).background(card)
        .combinedClickable(onLongClick = { hasMenu = true }) { if (canPlay) play(context, item) else hasMenu = true }.padding(12.dp),
      Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
    ) {
      Thumbnail(item.thumbnail, item.file, item.options.kind == MediaKind.audio, 96.dp)
      Column(Modifier.weight(1f), Arrangement.spacedBy(4.dp)) {
        Text(item.title.keepingUnits(), style = MaterialTheme.typography.titleSmall, minLines = lines, maxLines = lines, overflow = TextOverflow.Ellipsis)
        val color = if (item.state == MediaItem.State.paused) LocalStatusColors.current.resting else LocalStatusColors.current.download
        MediaProgress(item, item.isActive || item.state == MediaItem.State.paused, MaterialTheme.typography.bodySmall.copy(fontFeatureSettings = "tnum"), color)
      }
      Box {
        MediaButtons(app, item, resume)
        MediaMenu(app, item, hasMenu, canPlay, resume) { hasMenu = false }
      }
    }
  }
}

@Composable
internal fun MediaMenu(app: AppModel, item: MediaItem, isOpen: Boolean, canPlay: Boolean, resume: () -> Unit, close: () -> Unit) {
  val context = LocalContext.current
  val store = app.swirl.media
  // A server's file is on the server: this phone can't hand it to another app.
  val shownServer by app.swirl.remote.chosen.collectAsStateWithLifecycle()
  val file = item.file?.let(::File)?.takeIf { item.state == MediaItem.State.finished && item.cloud == null && shownServer == null }
  DropdownMenu(isOpen, close, shape = MaterialTheme.shapes.large) {
    @Composable
    fun item(icon: Int, title: String, color: Color = MaterialTheme.colorScheme.onSurface, act: () -> Unit) =
      DropdownMenuItem({ Text(title, color = color) }, { close(); act() }, leadingIcon = { Icon(painterResource(icon), null, tint = color) })
    if (canPlay) item(R.drawable.ic_play, stringResource(if (item.state == MediaItem.State.finished) R.string.play else R.string.play_now)) { play(context, item) }
    if (file != null) {
      item(R.drawable.ic_open_in_new, stringResource(R.string.open_with)) { Folders.openWith(context, file) }
      item(R.drawable.ic_share, stringResource(R.string.share)) { Folders.share(context, listOf(file)) }
    }
    if (item.state == MediaItem.State.finished) item(if (item.cloud == null) R.drawable.ic_folder else R.drawable.ic_cloud, stringResource(if (item.cloud == null) R.string.show_in_files else R.string.show_in_cloud)) { app.reveal(item) }
    if (item.isActive) item(R.drawable.ic_pause, stringResource(R.string.pause)) { store.pause(item.id) }
    if (item.state == MediaItem.State.paused) item(R.drawable.ic_play, stringResource(R.string.resume), act = resume)
    if (item.state == MediaItem.State.failed) item(R.drawable.ic_refresh, stringResource(R.string.try_again), act = resume)
    HorizontalDivider()
    item(R.drawable.ic_link, stringResource(R.string.copy_link)) { app.copy(item.url) }
    item(R.drawable.ic_web, stringResource(R.string.open_in_browser)) { Folders.start(context, Intent(Intent.ACTION_VIEW, item.url.toUri())) }
    HorizontalDivider()
    item(R.drawable.ic_close, stringResource(R.string.remove_from_list), MaterialTheme.colorScheme.error) { app.requestRemoval(item) }
  }
}
