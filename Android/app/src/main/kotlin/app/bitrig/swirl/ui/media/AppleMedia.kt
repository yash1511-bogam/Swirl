package app.bitrig.swirl.ui.media

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyGridItemSpanScope
import androidx.compose.foundation.lazy.grid.LazyGridScope
import androidx.compose.foundation.lazy.grid.LazyGridState
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.lazy.grid.rememberLazyGridState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.ReadOnlyComposable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalResources
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.LineBreak
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.max
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.AudioFormat
import app.bitrig.swirl.engine.MediaInfo
import app.bitrig.swirl.engine.MediaItem
import app.bitrig.swirl.engine.MediaKind
import app.bitrig.swirl.engine.MediaOptions
import app.bitrig.swirl.engine.VideoFormat
import app.bitrig.swirl.engine.WebDownload
import app.bitrig.swirl.engine.WebState
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.feel.SwipeOption
import app.bitrig.swirl.feel.SwipeRow
import app.bitrig.swirl.store.SaveLocation
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.system.keepingUnits
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.add.FindField
import app.bitrig.swirl.ui.add.Introduction
import app.bitrig.swirl.ui.add.Line
import app.bitrig.swirl.ui.add.MainButton
import app.bitrig.swirl.ui.add.MenuItem
import app.bitrig.swirl.ui.add.MoreIcon
import app.bitrig.swirl.ui.add.PlaceRow
import app.bitrig.swirl.ui.add.PlainField
import app.bitrig.swirl.ui.add.WidePage
import app.bitrig.swirl.ui.add.captionStyle
import app.bitrig.swirl.ui.add.roomAround
import app.bitrig.swirl.ui.add.touchCard
import app.bitrig.swirl.ui.parts.Bar
import app.bitrig.swirl.ui.parts.Card
import app.bitrig.swirl.ui.parts.DropdownMenu
import app.bitrig.swirl.ui.parts.Empty
import app.bitrig.swirl.ui.parts.FilledIconButton
import app.bitrig.swirl.ui.parts.FilterChip
import app.bitrig.swirl.ui.parts.FittingText
import app.bitrig.swirl.ui.parts.IconButton
import app.bitrig.swirl.ui.parts.LoadingIndicator
import app.bitrig.swirl.ui.parts.SegmentedControl
import app.bitrig.swirl.ui.parts.Toggle
import app.bitrig.swirl.ui.parts.detail
import app.bitrig.swirl.ui.parts.details
import app.bitrig.swirl.ui.parts.hasLargeText
import app.bitrig.swirl.ui.parts.name
import app.bitrig.swirl.ui.parts.paper
import app.bitrig.swirl.ui.parts.titleLines
import app.bitrig.swirl.ui.shell.LocalSides
import app.bitrig.swirl.ui.shell.SidePage
import app.bitrig.swirl.ui.shell.Split
import app.bitrig.swirl.ui.shell.foldMargin
import app.bitrig.swirl.ui.shell.isOverFold
import app.bitrig.swirl.ui.shell.pageMargin
import app.bitrig.swirl.ui.shell.sideTop
import app.bitrig.swirl.ui.theme.LocalStatusColors
import app.bitrig.swirl.ui.theme.isTinyWindow

private val wholeLine: LazyGridItemSpanScope.() -> GridItemSpan = { GridItemSpan(maxLineSpan) }

/** Downloads in Swirl's own look: a search field, a capsule for links, and as many downloads of both kinds beside each other as fit. */
@Composable
internal fun AppleMedia(
  app: AppModel, items: List<MediaItem>, web: WebState, composer: ComposerModel, query: String, filter: DownloadsFilter, chooseFilter: (DownloadsFilter) -> Unit,
  search: (String) -> Unit,
) {
  val shown = DownloadEntry.list(items, web.downloads, filter, query)
  val isEmpty = items.isEmpty() && web.downloads.isEmpty()
  val hasFinished = filter != DownloadsFilter.files && items.any { it.state == MediaItem.State.finished } || filter != DownloadsFilter.media && web.downloads.any { it.state == WebDownload.State.done }
  /** The last request for the link field that was followed. Kept here because the field goes away while searching. */
  var handled by rememberSaveable { mutableIntStateOf(0) }
  LaunchedEffect(app.mediaRequest) { if (app.mediaRequest > handled) search("") }
  // While a link is being prepared, its choices come first.
  val isComposing = composer.isComposing
  // On both sides of a fold, what's wanted is on the first one, and what's there on the second.
  val fold = LocalSides.current
  val list = rememberLazyGridState()
  val hint = stringResource(R.string.search)
  val links: LazyGridScope.() -> Unit = {
    if (isEmpty && !isComposing && web.pageOffer == null && fold == null) item("welcome", wholeLine) {
      Introduction(R.drawable.ic_download, stringResource(R.string.downloads_title), stringResource(R.string.downloads_detail), Modifier.animateItem())
    }
    web.pageOffer?.let { offer -> item("offer", wholeLine) { PageOfferCard(app, offer, Modifier.animateItem()) } }
    item("links", wholeLine) { LinkBar(app, composer, isEmpty || fold != null, handled) { handled = it } }
    if (composer.web.facts != null) item("kind", wholeLine) { KindRow(composer, Modifier.animateItem()) }
    val info = composer.info
    if (!composer.isMedia) item("web", wholeLine) { WebChoices(app, composer, Modifier.animateItem()) }
    else if (composer.links.size > 1 || info != null) item("choices", wholeLine) { Choices(app, composer, info, Modifier.animateItem()) }
  }
  val downloads: LazyGridScope.(Int) -> Unit = { lines ->
    item("title", wholeLine) { DownloadsHeader(app, filter, hasFinished, chooseFilter) }
    if (shown.isEmpty()) item("none", wholeLine) {
      if (query.isBlank()) Empty(stringResource(R.string.web_no_downloads), stringResource(R.string.web_none_of_kind), icon = R.drawable.ic_download)
      else Empty(stringResource(R.string.no_results), stringResource(R.string.no_results_detail, query), icon = R.drawable.ic_search)
    }
    items(shown, { it.key }) { entry ->
      when (entry) {
        is DownloadEntry.Media -> MediaCard(app, entry.item, Modifier.animateItem(), lines)
        is DownloadEntry.Web -> WebCard(app, entry.download, Modifier.animateItem(), lines)
      }
    }
  }

  Split({
    SidePage { padding ->
      if (isEmpty) Box(Modifier.fillMaxSize().padding(padding).verticalScroll(rememberScrollState()).padding(16.dp), Alignment.Center) {
        Introduction(R.drawable.ic_download, stringResource(R.string.downloads_title), stringResource(R.string.downloads_detail))
      } else MediaGrid(list, padding, padding.calculateTopPadding() + sideTop, shown.map { it.title }) { lines ->
        item("search", wholeLine) { FindField(query, search, hint) }
        downloads(lines)
      }
    }
  }) {
    WidePage(stringResource(R.string.downloads)) { padding ->
      MediaGrid(if (fold == null) list else rememberLazyGridState(), padding, padding.calculateTopPadding() + 4.dp, shown.map { it.title }) { lines ->
        if (fold != null) return@MediaGrid links()
        if (!isEmpty && !isComposing) item("search", wholeLine) { FindField(query, search, hint) }
        if (query.isBlank()) links()
        if (!isEmpty) downloads(lines)
      }
    }
  }
}

/**
 * As many cards beside each other as fit.
 * @param content What's in it, with how many lines every title gets.
 */
@Composable
private fun MediaGrid(list: LazyGridState, padding: PaddingValues, top: Dp, titles: List<String>, content: LazyGridScope.(Int) -> Unit) = BoxWithConstraints {
  // On both sides of a fold the cards end where everything else does.
  val across = if (isOverFold) foldMargin * 2 else 12.dp
  // All cards are equally tall: each has room for as many lines as the longest title needs, for the bar, and for one line about how it's going.
  val inside = maxWidth - pageMargin * 2
  val columns = ((inside + across) / (320.dp + across)).toInt().coerceAtLeast(1)
  val room = (inside - across * (columns - 1)) / columns - 164.dp
  val lines = titleLines(titles.map { it.keepingUnits() }, mediaTitle, room, if (hasLargeText) 4 else 2)
  LazyVerticalGrid(
    // One that's narrower than a card should be still has a column.
    GridCells.Fixed(columns), Modifier.fillMaxSize(), list, contentPadding = roomAround(padding, top), verticalArrangement = Arrangement.spacedBy(12.dp), horizontalArrangement = Arrangement.spacedBy(across),
  ) { content(lines) }
}

// Links

private val mediaTitle: TextStyle
  @Composable @ReadOnlyComposable get() = MaterialTheme.typography.labelLarge.copy(lineBreak = LineBreak.Heading)

/**
 * The bar of a download and a line about how it's going. Both have their room in every card, so that the cards are equally tall and nothing jumps when one is done.
 * What went wrong takes the room of the bar as well.
 */
@Composable
internal fun MediaProgress(item: MediaItem, hasBar: Boolean, style: TextStyle, color: Color) {
  val line = with(LocalDensity.current) { style.lineHeight.toDp() }
  val quiet = MaterialTheme.colorScheme.onSurfaceVariant
  Column(Modifier.fillMaxWidth().height(max(line * 2, line + 16.dp)), Arrangement.spacedBy(4.dp)) {
    val words = item.details(LocalResources.current).map { it.keepingUnits() }
    if (item.state == MediaItem.State.failed) return@Column Text(words.first(), color = MaterialTheme.colorScheme.error, style = style, maxLines = 2, overflow = TextOverflow.Ellipsis)
    Box(Modifier.fillMaxWidth().height(12.dp), Alignment.Center) { if (hasBar) Bar(item.fraction ?: if (item.state == MediaItem.State.converting) 1.0 else 0.0, color, isMoving = item.isRunning) }
    FittingText(words, Modifier.fillMaxWidth(), quiet, style)
  }
}

/** The capsule that links are pasted into, with what there is to say about them. */
@Composable
private fun LinkBar(app: AppModel, composer: ComposerModel, isWelcoming: Boolean, handled: Int, handle: (Int) -> Unit) {
  val context = LocalContext.current
  val focus = remember { FocusRequester() }
  val manager = LocalFocusManager.current
  LaunchedEffect(app.mediaRequest) {
    if (app.mediaRequest > handled && app.asksForLink && composer.links.isEmpty()) focus.requestFocus()
    handle(app.mediaRequest)
  }
  fun go() {
    manager.clearFocus()
    if (!composer.isMedia && !composer.web.isInspecting) composer.addFiles() else if (composer.info == null || composer.isLooking || composer.web.isInspecting) composer.lookUp() else composer.download()
  }
  val isBusy = composer.isLooking || composer.web.isInspecting
  Column(Modifier.fillMaxWidth(), Arrangement.spacedBy(12.dp), Alignment.CenterHorizontally) {
    Row(Modifier.fillMaxWidth().paper(RoundedCornerShape(30.dp)).heightIn(min = 60.dp).padding(start = 18.dp, end = 6.dp, top = 6.dp, bottom = 6.dp), verticalAlignment = Alignment.CenterVertically) {
      Icon(painterResource(R.drawable.ic_link), null, Modifier.size(26.dp), MaterialTheme.colorScheme.onSurfaceVariant)
      PlainField(
        composer.text, composer::type, stringResource(R.string.paste_links), Modifier.weight(1f).focusRequester(focus).heightIn(min = 48.dp).padding(horizontal = 10.dp), stringResource(R.string.paste_links), lines = 1..5,
        keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, keyboardType = KeyboardType.Uri, imeAction = ImeAction.Go), done = ::go)
      if (composer.text.isEmpty()) FilledIconButton({ composer.paste(context) }) { Icon(painterResource(R.drawable.ic_paste), stringResource(R.string.paste), Modifier.size(22.dp)) }
      else {
        IconButton(composer::clear) { Icon(painterResource(R.drawable.ic_cancel), stringResource(R.string.clear), Modifier.size(24.dp), MaterialTheme.colorScheme.onSurfaceVariant) }
        if (composer.web.isInspecting || composer.isMedia && (composer.links.isEmpty() || composer.isLooking || composer.info == null)) FilledIconButton(::go, enabled = !isBusy) {
          if (isBusy) LoadingIndicator(Modifier.size(26.dp)) else Icon(painterResource(R.drawable.ic_arrow_forward), stringResource(R.string.continue_button), Modifier.size(24.dp))
        }
      }
    }
    composer.note?.let { Notice(stringResource(it.text), it.isProblem) }
    // Several links get a row each instead, and files their own card.
    if (composer.isMedia && composer.links.size <= 1 && composer.info == null) {
      val problem = composer.links.firstOrNull()?.problem
      when {
        problem != null -> Notice(problem, true)
        isBusy -> Quiet(stringResource(R.string.looking_up), isLarge = true)
        isWelcoming && composer.note == null -> Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(8.dp)) {
          Quiet(stringResource(R.string.media_hint_several))
          Quiet(stringResource(R.string.downloads_hint_series))
          Quiet(stringResource(R.string.media_hint_sites))
        }
      }
    }
  }
}

@Composable
private fun Quiet(text: String, isLarge: Boolean = false) = Text(
  text, Modifier.widthIn(max = 560.dp).padding(horizontal = 8.dp), MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.Center,
  style = if (isLarge) MaterialTheme.typography.bodyMedium else MaterialTheme.typography.bodySmall)

/** In the middle, unlike `Note`, which belongs to a card above it. */
@Composable
private fun Notice(text: String, isProblem: Boolean) = Row(Modifier.padding(horizontal = 8.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
  val color = if (isProblem) LocalStatusColors.current.warning else MaterialTheme.colorScheme.onSurfaceVariant
  Icon(painterResource(if (isProblem) R.drawable.ic_warning else R.drawable.ic_info), null, Modifier.size(20.dp), color)
  Text(text, Modifier.weight(1f, fill = false), color, style = MaterialTheme.typography.bodyMedium)
}

// Choices

/** Format, quality and place for what the links lead to. */
@Composable
private fun Choices(app: AppModel, composer: ComposerModel, info: MediaInfo?, modifier: Modifier) = Card(modifier) {
  val resources = LocalResources.current
  val haptics = LocalHaptics.current
  val options = composer.options
  Column(Modifier.padding(16.dp), Arrangement.spacedBy(16.dp)) {
    if (composer.links.size > 1) LinkList(composer)
    else if (info != null) {
      val words: @Composable (Modifier) -> Unit = { room ->
        Column(room, Arrangement.spacedBy(4.dp)) {
          Text(info.title, style = MaterialTheme.typography.titleMedium, maxLines = if (hasLargeText) 6 else 3, overflow = TextOverflow.Ellipsis)
          Text(info.detail(resources), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium, maxLines = 2, overflow = TextOverflow.Ellipsis)
        }
      }
      if (hasLargeText) Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Thumbnail(info.thumbnail, null, !info.hasVideo, 136.dp)
        words(Modifier)
      } else Row(horizontalArrangement = Arrangement.spacedBy(12.dp), verticalAlignment = Alignment.CenterVertically) {
        Thumbnail(info.thumbnail, null, !info.hasVideo, 136.dp)
        words(Modifier.weight(1f))
      }
    }
    if (info == null) return@Column
    if (info.hasVideo) SegmentedControl(MediaKind.entries, options.kind, { stringResource(if (it == MediaKind.video) R.string.video else R.string.audio) }) {
      if (it != options.kind) haptics.select()
      composer.options = options.copy(kind = it)
    }
    if (options.kind == MediaKind.video) {
      ChoiceChips(stringResource(R.string.format), VideoFormat.entries, options.videoFormat, { it.name(resources) }) { composer.options = options.copy(videoFormat = it) }
      ChoiceChips(
        stringResource(R.string.quality), listOf(null) + info.choices.map { it.height }, options.maxHeight,
        { height -> if (height == null) resources.getString(R.string.best) else info.choices.firstOrNull { it.height == height }?.title ?: "${height}p" }) { composer.options = options.copy(maxHeight = it) }
      if (options.videoFormat == VideoFormat.mp4 && info.entries.isEmpty() && !info.isCompatible(options.maxHeight)) ConvertRow(options.convertsForQuickTime) { composer.options = options.copy(convertsForQuickTime = it) }
    } else {
      ChoiceChips(stringResource(R.string.format), AudioFormat.entries, options.audioFormat, { it.name(resources) }) { composer.options = options.copy(audioFormat = it) }
      if (options.audioFormat.hasBitrate) ChoiceChips(
        stringResource(R.string.quality), listOf(null) + MediaOptions.bitrates, options.audioBitrate,
        { rate -> if (rate == null) resources.getString(R.string.best) else resources.getString(R.string.kbps, rate) }) { composer.options = options.copy(audioBitrate = it) }
    }
    Column {
      val settings by app.settings.state.collectAsStateWithLifecycle()
      val place = composer.place ?: app.settings.downloadLocation
      Line()
      PlaceRow(app, place, asksLater = composer.place == null && settings.asksWhereToSave && place is SaveLocation.Folder, sides = 0.dp, hasNote = true, server = true) { composer.place = it }
      // The button floats at the end of the page, where it's always seen. Outside a flip phone there's no room for that.
      if (isTinyWindow) MainButton(
        stringResource(if (composer.ready.size == 1 && info.entries.isEmpty()) R.string.download_file else R.string.download_all), R.drawable.ic_download, !composer.isLooking, R.drawable.ic_arrow_down,
        composer.size(info)?.let { stringResource(R.string.about_size, Format.bytes(it)) }, isOnCard = true, act = composer::download)
    }
  }
}

/** Every choice at once, so none has to be looked for in a menu. */
@Composable
private fun <T> ChoiceChips(title: String, choices: List<T>, chosen: T, name: (T) -> String, choose: (T) -> Unit) {
  val haptics = LocalHaptics.current
  // The chips have room around them for being touched, which counts as part of the space between them.
  Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
    Text(title, Modifier.semantics { heading() }, MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.Medium)
    FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(2.dp)) {
      choices.forEach { choice ->
        FilterChip(
          choice == chosen,
          {
            if (choice != chosen) haptics.select()
            choose(choice)
          }, { Text(name(choice)) }, isOnCard = true)
      }
    }
  }
}

@Composable
private fun ConvertRow(isOn: Boolean, change: (Boolean) -> Unit) {
  val haptics = LocalHaptics.current
  Row(
    Modifier.fillMaxWidth().toggleable(isOn, role = Role.Switch) {
      change(it)
      haptics.switched(it)
    }, Arrangement.spacedBy(16.dp), Alignment.CenterVertically,
  ) {
    Column(Modifier.weight(1f)) {
      Text(stringResource(R.string.convert), style = MaterialTheme.typography.bodyLarge)
      Text(stringResource(R.string.convert_detail), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
    }
    Toggle(isOn, null)
  }
}

@Composable
private fun LinkList(composer: ComposerModel) {
  val resources = LocalResources.current
  val colors = MaterialTheme.colorScheme
  val warning = LocalStatusColors.current.warning
  val failures = composer.links.count { it.problem != null }
  Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
    Text(pluralStringResource(R.plurals.links_count, composer.links.size, composer.links.size), style = MaterialTheme.typography.titleMedium)
    val hasFailures = failures > 0 && !composer.isLooking
    Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
      if (hasFailures) Icon(painterResource(R.drawable.ic_warning), null, Modifier.size(18.dp), warning)
      Text(
        when {
          composer.isLooking -> pluralStringResource(R.plurals.links_checked, composer.links.size, composer.links.count { !it.isLooking }, composer.links.size)
          hasFailures -> pluralStringResource(R.plurals.links_failed, failures, failures)
          else -> stringResource(R.string.links_ready)
        }, color = if (hasFailures) warning else colors.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium.copy(fontFeatureSettings = "tnum"))
    }
  }
  Column {
    composer.links.forEachIndexed { index, entry ->
      key(entry.link) {
        if (index > 0) Line(78.dp)
        Row(Modifier.fillMaxWidth().padding(vertical = 4.dp), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
          Box(Modifier.size(66.dp, 38.dp), Alignment.Center) {
            if (entry.isLooking) LoadingIndicator(Modifier.size(24.dp))
            else if (entry.info != null) Thumbnail(entry.info.thumbnail, null, !entry.info.hasVideo, 66.dp, corner = 8.dp)
            else Icon(painterResource(R.drawable.ic_warning), null, Modifier.size(22.dp), warning)
          }
          Column(Modifier.weight(1f), Arrangement.spacedBy(2.dp)) {
            Text(entry.info?.title ?: entry.label, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.Medium, maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
            Text(
              entry.problem ?: entry.info?.detail(resources) ?: stringResource(R.string.looking_up), color = if (entry.problem != null) warning else colors.onSurfaceVariant, style = captionStyle,
              maxLines = if (entry.problem != null) 3 else 1, overflow = TextOverflow.Ellipsis)
          }
          LinkMenu(composer, entry)
        }
      }
    }
  }
}

@Composable
private fun LinkMenu(composer: ComposerModel, entry: LinkEntry) = Box {
  var isOpen by remember { mutableStateOf(false) }
  IconButton({ isOpen = true }) { MoreIcon() }
  DropdownMenu(isOpen, { isOpen = false }) {
    if (entry.problem != null) MenuItem(R.drawable.ic_refresh, stringResource(R.string.try_again)) {
      isOpen = false
      composer.retry(entry.link)
    }
    MenuItem(R.drawable.ic_close, stringResource(R.string.remove_link), isDangerous = true) {
      isOpen = false
      composer.remove(entry.link)
    }
  }
}

// Downloads

/**
 * One download. Touching it plays it or tries again, and everything else is in its menu and under it on both sides.
 * @param lines How many its title has room for, which are the same in all cards.
 */
@Composable
private fun MediaCard(app: AppModel, item: MediaItem, modifier: Modifier, lines: Int) {
  val context = LocalContext.current
  val haptics = LocalHaptics.current
  val store = app.swirl.media
  val colors = MaterialTheme.colorScheme
  val status = LocalStatusColors.current
  val shape = RoundedCornerShape(22.dp)
  var hasMenu by remember { mutableStateOf(false) }
  val hasFailed = item.state == MediaItem.State.failed
  val canPlay = item.canPlay
  val resume: () -> Unit = { if (hasFailed) store.retry(item.id) else store.resume(item.id) }
  val main = when {
    item.isActive -> SwipeOption(R.drawable.ic_pause, status.warning, Color.White) { store.pause(item.id) }
    item.state == MediaItem.State.finished -> SwipeOption(if (item.cloud == null) R.drawable.ic_folder else R.drawable.ic_cloud, colors.primary, colors.onPrimary) { app.reveal(item) }
    else -> SwipeOption(if (hasFailed) R.drawable.ic_refresh else R.drawable.ic_play, status.upload, Color.White, resume)
  }
  SwipeRow(main, SwipeOption(R.drawable.ic_close, colors.error, colors.onError) { app.requestRemoval(item) }, shape, modifier) {
    Row(
      Modifier.touchCard(shape, stringResource(if (canPlay) R.string.play else if (hasFailed) R.string.try_again else R.string.more), stringResource(R.string.more), { hasMenu = true }) {
        if (canPlay) play(context, item)
        else if (hasFailed) {
          haptics.select()
          resume()
        } else hasMenu = true
      }.fillMaxWidth().heightIn(min = 108.dp).padding(start = 12.dp, end = 4.dp),
      verticalAlignment = Alignment.CenterVertically,
    ) {
      Thumbnail(item.thumbnail, item.file, item.options.kind == MediaKind.audio, 100.dp)
      Spacer(Modifier.width(12.dp))
      Column(Modifier.weight(1f), Arrangement.spacedBy(4.dp)) {
        Text(item.title.keepingUnits(), style = mediaTitle, minLines = lines, maxLines = lines, overflow = TextOverflow.Ellipsis)
        val isConverting = item.state == MediaItem.State.converting
        val color = if (item.state == MediaItem.State.paused) status.resting else if (isConverting) status.checking else status.download
        MediaProgress(item, item.isActive || item.state == MediaItem.State.paused, captionStyle, color)
      }
      Spacer(Modifier.width(4.dp))
      Box {
        MediaButtons(app, item, resume)
        MediaMenu(app, item, hasMenu, canPlay, resume) { hasMenu = false }
      }
    }
  }
}

/** Play, and below it what fits: the folder once it's there, and pause or resume until then. */
@Composable
internal fun MediaButtons(app: AppModel, item: MediaItem, resume: () -> Unit) {
  val context = LocalContext.current
  Column(horizontalAlignment = Alignment.CenterHorizontally) {
    if (item.state != MediaItem.State.failed) RoundButton(R.drawable.ic_play, stringResource(R.string.play), isMain = true, isOn = item.canPlay) { play(context, item) }
    when (item.state) {
      MediaItem.State.finished -> RoundButton(if (item.cloud == null) R.drawable.ic_folder else R.drawable.ic_cloud, stringResource(if (item.cloud == null) R.string.show_in_files else R.string.show_in_cloud)) { app.reveal(item) }
      MediaItem.State.paused -> RoundButton(R.drawable.ic_arrow_down, stringResource(R.string.resume), act = resume)
      MediaItem.State.failed -> RoundButton(R.drawable.ic_refresh, stringResource(R.string.try_again), act = resume)
      else -> RoundButton(R.drawable.ic_pause, stringResource(R.string.pause)) { app.swirl.media.pause(item.id) }
    }
  }
}

@Composable
private fun RoundButton(icon: Int, title: String, isMain: Boolean = false, isOn: Boolean = true, act: () -> Unit) {
  val haptics = LocalHaptics.current
  val colors = MaterialTheme.colorScheme
  IconButton({ haptics.select(); act() }, Modifier.size(48.dp), enabled = isOn) {
    Box(Modifier.size(36.dp).alpha(if (isOn) 1f else 0.35f).background(if (isMain) colors.primary else colors.primary.copy(alpha = 0.14f), CircleShape), Alignment.Center) {
      Icon(painterResource(icon), title, Modifier.size(20.dp), if (isMain) colors.onPrimary else colors.primary)
    }
  }
}
