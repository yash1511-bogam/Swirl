package app.bitrig.swirl.ui.shell

import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInHorizontally
import androidx.compose.animation.slideOutHorizontally
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.consumeWindowInsets
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Snackbar
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.feel.LocalReduceMotion
import app.bitrig.swirl.feel.PageStack
import app.bitrig.swirl.feel.Springs
import app.bitrig.swirl.glass.backdropSource
import app.bitrig.swirl.glass.rememberBackdrop
import app.bitrig.swirl.store.Tab
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.PageContent
import app.bitrig.swirl.ui.SheetContent
import app.bitrig.swirl.ui.cloud.CloudPage
import app.bitrig.swirl.ui.feeds.FeedsPage
import app.bitrig.swirl.ui.media.MediaPage
import app.bitrig.swirl.ui.parts.Empty
import app.bitrig.swirl.ui.parts.LocalFloatingSpace
import app.bitrig.swirl.ui.parts.canvas
import app.bitrig.swirl.ui.settings.SettingsPage
import app.bitrig.swirl.ui.transfers.TransfersPage

/** How the window is laid out: a tab bar on phones, a rail in landscape and on small tablets, and a sidebar beside two panes on large ones. */
enum class Layout { Phone, Rail, Sidebar }

@Composable
fun Shell(app: AppModel) {
  val pickTorrent = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { files -> files.forEach(app::open) }
  val pick = {
    // Many providers don't know the type of torrent files, so anything can be picked.
    pickTorrent.launch(arrayOf("application/x-bittorrent", "application/octet-stream", "*/*"))
  }
  BoxWithConstraints(Modifier.fillMaxSize().background(canvas)) {
    val layout = when {
      maxWidth >= 1040.dp -> Layout.Sidebar
      maxWidth >= 600.dp -> Layout.Rail
      else -> Layout.Phone
    }
    val isLarge = maxWidth >= 1040.dp
    if (layout == Layout.Phone) {
      PageStack(app.pages, app::back, below = { Sections(app, layout, pick) }) { PageContent(app, it, app::back) }
    } else {
      Row(Modifier.fillMaxSize()) {
        if (layout == Layout.Rail) Rail(app, choices(app, pick)) else Sidebar(app, choices(app, pick))
        val hasTwoPanes = isLarge && app.tab == Tab.transfers
        val start = WindowInsets.safeDrawing.only(WindowInsetsSides.Start)
        Box(Modifier.weight(1f).fillMaxHeight().consumeWindowInsets(start).clipToBounds()) {
          if (hasTwoPanes) TwoPanes(app, layout, pick)
          else PageStack(app.pages, app::back, below = { Sections(app, layout, pick) }) { PageContent(app, it, app::back) }
        }
      }
    }
    Dialogs(app)
  }
}

/** The list, and the chosen transfer beside it. */
@Composable
private fun TwoPanes(app: AppModel, layout: Layout, pick: () -> Unit) {
  Row(Modifier.fillMaxSize()) {
    Box(Modifier.weight(1f).consumeWindowInsets(WindowInsets.safeDrawing.only(WindowInsetsSides.End))) { Sections(app, layout, pick) }
    Box(Modifier.width(440.dp).fillMaxHeight().clipToBounds()) {
      val page = app.pages.lastOrNull()
      AnimatedContent(page, transitionSpec = { fadeIn(Springs.medium()) togetherWith fadeOut(Springs.light()) }, label = "detail") { name ->
        if (name != null) PageContent(app, name, app::back)
        else Box(Modifier.fillMaxSize().background(canvas), Alignment.Center) {
          Empty(stringResource(R.string.no_selection), stringResource(R.string.no_selection_detail), icon = R.drawable.ic_info)
        }
      }
    }
  }
}

/** The current section, with everything that floats over it. */
@Composable
private fun Sections(app: AppModel, layout: Layout, pick: () -> Unit) {
  val backdrop = rememberBackdrop()
  val state by app.transfers.state.collectAsStateWithLifecycle()
  val media by app.swirl.media.items.collectAsStateWithLifecycle()
  val feeds by app.swirl.feeds.state.collectAsStateWithLifecycle()
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val holder = rememberSaveableStateHolder()
  val reduceMotion = LocalReduceMotion.current
  var isAdding by remember { mutableStateOf(false) }
  LaunchedEffect(app.sheet, app.pages.size) { isAdding = false }
  val snackbar = remember { SnackbarHostState() }
  LaunchedEffect(Unit) { app.news.collect { snackbar.showSnackbar(it) } }

  // Nothing floats over the keyboard, so there's room for what's being searched.
  val keyboard = WindowInsets.ime
  val density = LocalDensity.current
  val isTyping by remember(keyboard, density) { derivedStateOf { keyboard.getBottom(density) > 0 } }
  val floating = if (isTyping) 0.dp else (if (layout == Layout.Phone) 70.dp else 0.dp) + capsule(app, state, media).height
  Box(Modifier.fillMaxSize()) {
    Box(Modifier.fillMaxSize().backdropSource(backdrop, canvas)) {
      CompositionLocalProvider(LocalFloatingSpace provides floating) {
        AnimatedContent(
          app.tab,
          transitionSpec = {
            val side = if (targetState.ordinal > initialState.ordinal) 1 else -1
            if (reduceMotion) fadeIn() togetherWith fadeOut()
            else (slideInHorizontally(Springs.medium()) { it / 7 * side } + fadeIn(Springs.medium())) togetherWith (slideOutHorizontally(Springs.medium()) { -it / 7 * side } + fadeOut(Springs.light()))
          },
          label = "section",
        ) { tab ->
          holder.SaveableStateProvider(tab.name) {
            Box(Modifier.fillMaxSize().background(canvas)) {
              when (tab) {
                Tab.transfers -> TransfersPage(app, pick)
                Tab.media -> MediaPage(app)
                Tab.cloud -> CloudPage(app)
                Tab.feeds -> FeedsPage(app)
                Tab.settings -> SettingsPage(app)
              }
            }
          }
        }
      }
    }
    PlusMenu(
      isAdding, choices(app, pick), backdrop,
      Modifier.align(Alignment.BottomEnd).windowInsetsPadding(WindowInsets.safeDrawing).padding(end = 12.dp, bottom = 84.dp, top = 20.dp)) { isAdding = false }
    Column(
      Modifier.align(Alignment.BottomCenter).fillMaxWidth().windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal + WindowInsetsSides.Bottom)),
      horizontalAlignment = Alignment.CenterHorizontally,
    ) {
      SnackbarHost(snackbar) { Snackbar(it, shape = MaterialTheme.shapes.large) }
      if (!isAdding && !isTyping) FloatingCapsule(app, state, media, settings.alternativeSpeedsEnabled, backdrop)
      if (layout == Layout.Phone && !isTyping) {
        Row(Modifier.widthIn(max = 520.dp).padding(start = 12.dp, end = 12.dp, bottom = 8.dp), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
          TabBar(app.tab, mapOf(Tab.feeds to feeds.unread, Tab.media to media.count { it.isActive }), backdrop, Modifier.weight(1f)) {
            isAdding = false
            app.tab = it
          }
          PlusButton(isAdding, backdrop) { isAdding = !isAdding }
        }
      }
    }
  }
}

@Composable
private fun choices(app: AppModel, pick: () -> Unit) = listOf(
  PlusChoice(R.drawable.ic_note_add, stringResource(R.string.open_torrent), pick),
  PlusChoice(R.drawable.ic_add_link, stringResource(R.string.add_magnet_dots)) { app.sheet = SheetContent.Magnet() },
  PlusChoice(R.drawable.ic_video_library, stringResource(R.string.download_media_dots)) { app.downloadMedia() },
  PlusChoice(R.drawable.ic_rss, stringResource(R.string.add_feed_dots)) { app.sheet = SheetContent.Feed() },
  PlusChoice(R.drawable.ic_upload, stringResource(R.string.create_torrent_dots)) { app.sheet = SheetContent.Create },
  PlusChoice(R.drawable.ic_paste, stringResource(R.string.paste_link)) { app.paste() },
)

