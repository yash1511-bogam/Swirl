package app.bitrig.swirl.player

import android.content.Context
import android.content.pm.ActivityInfo
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.media.AudioManager
import androidx.activity.compose.LocalActivity
import androidx.annotation.OptIn
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.animate
import androidx.compose.animation.core.animateDpAsState
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.calculateZoom
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Icon
import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.GraphicsLayerScope
import androidx.compose.ui.graphics.Shadow
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.positionChange
import androidx.compose.ui.input.pointer.util.VelocityTracker
import androidx.compose.ui.input.pointer.util.addPointerInputChange
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.ProgressBarRangeInfo
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.progressBarRangeInfo
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.setProgress
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.media3.common.C
import androidx.media3.common.Player
import androidx.media3.common.TrackSelectionOverride
import androidx.media3.common.Tracks
import androidx.media3.common.util.UnstableApi
import app.bitrig.swirl.R
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.feel.LocalReduceMotion
import app.bitrig.swirl.feel.Springs
import app.bitrig.swirl.feel.rubber
import app.bitrig.swirl.glass.glass
import app.bitrig.swirl.store.PlayAddress
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.add.MenuItem
import app.bitrig.swirl.ui.add.MenuLine
import app.bitrig.swirl.ui.add.MenuTitle
import app.bitrig.swirl.ui.parts.Button
import app.bitrig.swirl.ui.parts.DropdownMenu
import app.bitrig.swirl.ui.parts.Empty
import app.bitrig.swirl.ui.parts.FillingArrow
import app.bitrig.swirl.ui.parts.LoadingIndicator
import app.bitrig.swirl.ui.theme.Fold
import java.util.Locale
import kotlin.math.abs
import kotlin.math.pow
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

// The player in Swirl's own look, as in iOS/App/Player/PlayerScreen.swift. Drag sideways to move through a film, up and down at the edges
// for brightness and volume, and down in the middle to put it away. Tap twice at a side to skip, and pinch to fill the screen.

/** Clear glass, which takes most of its colour from the film. */
private val clearGlass = Color(0xFF8E8E93).copy(alpha = 0.26f)

/** What a finger is doing with the film. */
internal class FilmTouch {
  sealed interface Shown
  data class Seek(val from: Long) : Shown
  data class Level(val icon: Int, val value: Float) : Shown
  data class Skip(val isForward: Boolean, val seconds: Int) : Shown
  data object Fast : Shown

  var shown by mutableStateOf<Shown?>(null)
  /** How far it's pulled down, in pixels. */
  var pull by mutableFloatStateOf(0f)
  var pinch by mutableFloatStateOf(1f)
  /** Where it would go on when the finger lets go now. */
  var scrub by mutableStateOf<Long?>(null)
  /** Where it was just let go, until the player has got there. */
  var goal by mutableLongStateOf(-1)

  /** The whole thing comes along with the finger, and gets smaller like something moving away. */
  fun place(layer: GraphicsLayerScope, isStill: Boolean, zoom: Float = 1f) = with(layer) {
    val away = (pull / 400.dp.toPx()).coerceIn(0f, 1f)
    val scale = (if (isStill) 1f else 1 - away * 0.25f) * zoom
    scaleX = scale
    scaleY = scale
    translationY = pull
  }

  fun time(state: Playback) = scrub ?: if (goal >= 0) goal else state.position
}

@Composable
internal fun BoxScope.AppleControls(
  player: Player?, state: Playback, name: String, problem: PlayProblem?, address: PlayAddress?, touch: FilmTouch, hasControls: Boolean, isLocked: Boolean, fills: Boolean, table: Fold?, toggle: () -> Unit, touched: () -> Unit,
  lock: (Boolean) -> Unit, fill: (Boolean) -> Unit, retry: () -> Unit, shrink: () -> Unit, close: () -> Unit,
) {
  val isStill = LocalReduceMotion.current
  LaunchedEffect(state) { if (touch.goal >= 0 && abs(state.position - touch.goal) < 1_500) touch.goal = -1 }
  if (player != null) FilmGestures(player, state, touch, isLocked, fills, fill, toggle, touched, close)
  val film = if (table != null) Modifier.fillMaxWidth().height(table.start) else Modifier.fillMaxSize()
  Box(Modifier.matchParentSize().graphicsLayer { touch.place(this, isStill) }) {
    if (problem != null) return@Box Trouble(problem, address, table, retry, close)
    Box(film) {
      if (state.isAudio) Sound(name, touch.time(state), state.duration)
      // With the controls showing, the middle one turns instead.
      if (state.isBuffering && (!hasControls || isLocked)) Spinner(Modifier.align(Alignment.Center))
    }
    AnimatedVisibility(hasControls, enter = fadeIn(), exit = fadeOut()) {
      Box(Modifier.fillMaxSize()) {
        // Dims the picture just enough to read white on it. Beside the picture there's nothing to dim.
        if (table == null) Box(Modifier.fillMaxSize().background(Brush.verticalGradient(0f to Color.Black.copy(alpha = 0.5f), 0.33f to Color.Transparent, 0.67f to Color.Transparent, 1f to Color.Black.copy(alpha = 0.55f))))
        Box(Modifier.fillMaxSize().belowFold(table).padding(horizontal = 16.dp, vertical = 12.dp)) {
          if (isLocked) GlassButton(R.drawable.ic_lock, stringResource(R.string.unlock_controls), 56.dp, Modifier.align(Alignment.BottomCenter), clearGlass) { lock(false) }
          else {
            TopRow(name, player, state, fills, fill, { lock(true) }, touched, shrink, close, Modifier.align(Alignment.TopCenter))
            if (player != null) {
              // They make room for the time while the film is dragged, and for how far it skipped.
              if (table != null || (touch.shown !is FilmTouch.Seek && touch.shown !is FilmTouch.Skip)) PlayButtons(player, state, Modifier.align(playAlignment).padding(playRoom(92.dp)), touched)
              Scrubber(player, state, touch, Modifier.align(Alignment.BottomCenter), touched)
            }
          }
        }
      }
    }
    Box(film) { TouchHint(touch) }
  }
}

@Composable
private fun Spinner(modifier: Modifier) {
  val buffering = stringResource(R.string.buffering)
  CompositionLocalProvider(LocalContentColor provides Color.White) { LoadingIndicator(modifier.size(40.dp).semantics { contentDescription = buffering }) }
}

/** Music has nothing to look at, so Swirl's icon fills up as it plays. */
@Composable
private fun BoxScope.Sound(name: String, time: Long, duration: Long) {
  Column(Modifier.align(Alignment.Center), Arrangement.spacedBy(24.dp), Alignment.CenterHorizontally) {
    val shape = RoundedCornerShape(41.dp)
    Box(
      Modifier.size(180.dp).background(Brush.verticalGradient(listOf(Color(0xFF2A2B30), Color(0xFF101114))), shape).border(0.75.dp, Color.White.copy(alpha = 0.12f), shape), Alignment.Center,
    ) { FillingArrow(112.dp, if (duration > 0) time.toDouble() / duration else 0.0) }
    Text(name, Modifier.padding(horizontal = 40.dp), Color.White, textAlign = TextAlign.Center, style = MaterialTheme.typography.titleLarge, maxLines = 3, overflow = TextOverflow.Ellipsis)
  }
}

// What the finger does

private enum class Drag { Seek, Brightness, Volume, Leave, Pinch }

@Composable
private fun FilmGestures(
  player: Player, state: Playback, touch: FilmTouch, isLocked: Boolean, fills: Boolean, fill: (Boolean) -> Unit, toggle: () -> Unit, touched: () -> Unit, close: () -> Unit,
) {
  val haptics = LocalHaptics.current
  val activity = LocalActivity.current
  val audio = LocalContext.current.getSystemService(Context.AUDIO_SERVICE) as AudioManager
  val scope = rememberCoroutineScope()
  val now by rememberUpdatedState(state)
  val isFilling by rememberUpdatedState(fills)
  val shown = touch.shown
  if (shown is FilmTouch.Skip) LaunchedEffect(shown) {
    delay(800)
    touch.shown = null
  }
  Box(
    Modifier.fillMaxSize()
      .pointerInput(player, isLocked) {
        detectTapGestures(
          onTap = { toggle() },
          onDoubleTap = { at ->
            if (isLocked) return@detectTapGestures
            val isForward = at.x > size.width / 2
            if (at.x > size.width / 3f && at.x < size.width * 2 / 3f) {
              haptics.switched(!now.isPlaying)
              playOrPause(player, now)
            } else {
              haptics.select()
              if (isForward) player.seekForward() else player.seekBack()
              // Tapping on adds up, as fast as the thumb likes.
              val before = (touch.shown as? FilmTouch.Skip)?.takeIf { it.isForward == isForward }?.seconds ?: 0
              touch.shown = FilmTouch.Skip(isForward, before + 10)
            }
          },
          onLongPress = {
            if (!isLocked && player.isPlaying) {
              haptics.lift()
              player.setPlaybackSpeed(2f)
              touch.shown = FilmTouch.Fast
            }
          },
          onPress = {
            tryAwaitRelease()
            if (touch.shown == FilmTouch.Fast) {
              player.setPlaybackSpeed(1f)
              haptics.disarmed()
              touch.shown = null
            }
          })
      }
      .pointerInput(player, isLocked) {
        if (isLocked) return@pointerInput
        awaitEachGesture {
          val down = awaitFirstDown(requireUnconsumed = false)
          val speed = VelocityTracker()
          var drag: Drag? = null
          var moved = Offset.Zero
          var zoom = 1f
          var willFill = isFilling
          var level = 0f
          var notch = 0
          var from = 0L
          var isFar = false
          while (true) {
            val event = awaitPointerEvent()
            if (event.changes.none { it.pressed }) break
            if ((drag == null || drag == Drag.Pinch) && event.changes.count { it.pressed } >= 2) {
              drag = Drag.Pinch
              zoom *= event.calculateZoom()
              touch.pinch = 1 + rubber(zoom - 1, 0.25f)
              // Clicks when letting go would change how the picture fits, and again when it no longer would.
              if ((zoom > 1) != willFill) {
                willFill = zoom > 1
                if (willFill == isFilling) haptics.disarmed() else haptics.armed()
              }
              event.changes.forEach { it.consume() }
              continue
            }
            val change = event.changes.firstOrNull { it.id == down.id } ?: break
            speed.addPointerInputChange(change)
            moved += change.positionChange()
            if (drag == null && touch.shown != FilmTouch.Fast && moved.getDistance() > viewConfiguration.touchSlop * 1.2f) {
              drag = when {
                abs(moved.x) > abs(moved.y) -> Drag.Seek
                down.position.x < size.width * 0.22f -> Drag.Brightness
                down.position.x > size.width * 0.78f -> Drag.Volume
                else -> Drag.Leave
              }
              from = touch.time(now)
              level = if (drag == Drag.Brightness) brightness(activity) else audio.getStreamVolume(AudioManager.STREAM_MUSIC).toFloat() / audio.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
              notch = if (drag == Drag.Seek) (from / 5_000).toInt() else (level * 10).toInt()
              moved = Offset.Zero
            }
            val kind = drag ?: continue
            if (kind == Drag.Pinch) continue
            change.consume()
            when (kind) {
              Drag.Seek -> if (now.duration > 0) {
                // A full width is two minutes, or the whole thing if it's shorter.
                val target = (from + (moved.x / size.width * minOf(now.duration, 120_000)).toLong()).coerceIn(0, now.duration)
                val step = (target / 5_000).toInt()
                if (step != notch) haptics.step()
                notch = step
                touch.scrub = target
                touch.shown = FilmTouch.Seek(from)
                touched()
              }
              Drag.Leave -> {
                touch.pull = if (moved.y > 0) moved.y else rubber(moved.y, 30.dp.toPx())
                val isPast = touch.pull > size.height * 0.35f
                if (isPast != isFar) if (isPast) haptics.armed() else haptics.disarmed()
                isFar = isPast
              }
              else -> {
                level = (level - change.positionChange().y / (size.height * 0.7f)).coerceIn(0f, 1f)
                val step = (level * 10).toInt()
                if (step != notch) haptics.step()
                notch = step
                if (kind == Drag.Brightness) activity?.window?.let { window -> window.attributes = window.attributes.apply { screenBrightness = level.coerceAtLeast(0.01f) } }
                else audio.setStreamVolume(AudioManager.STREAM_MUSIC, (level * audio.getStreamMaxVolume(AudioManager.STREAM_MUSIC)).toInt(), 0)
                touch.shown = FilmTouch.Level(if (kind == Drag.Brightness) R.drawable.ic_brightness else R.drawable.ic_volume, level)
              }
            }
          }
          when (drag) {
            Drag.Seek -> touch.scrub?.let { target ->
              touch.goal = target
              player.seekTo(target)
              touch.scrub = null
            }
            Drag.Leave -> {
              val velocity = speed.calculateVelocity().y
              // Where it would come to rest decides, so a short flick is enough.
              val leaves = touch.pull + velocity * 0.18f > size.height * 0.35f
              val end = if (leaves) size.height.toFloat() else 0f
              scope.launch { animate(touch.pull, end, velocity, if (leaves) Springs.heavy() else Springs.medium()) { value, _ -> touch.pull = value } }
              // A spring takes long for its last few pixels, which nobody sees.
              if (leaves) scope.launch {
                delay(260)
                close()
              }
            }
            Drag.Pinch -> {
              if (willFill != isFilling) fill(willFill)
              scope.launch { animate(touch.pinch, 1f, animationSpec = Springs.medium()) { value, _ -> touch.pinch = value } }
            }
            else -> {}
          }
          if (drag != null) touch.shown = null
        }
      })
}

private fun playOrPause(player: Player, state: Playback) {
  if (state.isEnded) player.seekTo(0)
  if (state.isPlaying) player.pause() else player.play()
}

/** Shows what the finger is changing: the time in the middle, brightness and volume at the top, and a skip at its side. */
@Composable
private fun BoxScope.TouchHint(touch: FilmTouch) {
  val strong = MaterialTheme.typography.titleMedium.copy(fontFeatureSettings = "tnum", shadow = Shadow(Color.Black.copy(alpha = 0.6f), blurRadius = 18f))
  when (val shown = touch.shown) {
    is FilmTouch.Seek -> touch.scrub?.let { target ->
      Column(Modifier.align(Alignment.Center), Arrangement.spacedBy(4.dp), Alignment.CenterHorizontally) {
        Text(Format.duration(target / 1000.0), color = Color.White, style = MaterialTheme.typography.displayMedium.copy(fontFeatureSettings = "tnum", shadow = strong.shadow))
        Text((if (target >= shown.from) "+" else "−") + Format.duration(abs(target - shown.from) / 1000.0), color = Color.White.copy(alpha = 0.75f), style = strong)
      }
    }
    is FilmTouch.Level -> TopCapsule(shown.icon) {
      Box(Modifier.size(130.dp, 6.dp).drawBehind {
        val round = CornerRadius(size.height / 2)
        drawRoundRect(Color.White.copy(alpha = 0.25f), cornerRadius = round)
        drawRoundRect(Color.White, size = Size((size.width * shown.value).coerceAtLeast(size.height), size.height), cornerRadius = round)
      })
    }
    FilmTouch.Fast -> TopCapsule(R.drawable.ic_force_start) { Text("2×", color = Color.White, style = MaterialTheme.typography.titleMedium) }
    is FilmTouch.Skip -> Column(
      Modifier.align(if (shown.isForward) Alignment.CenterEnd else Alignment.CenterStart).fillMaxWidth(0.38f).fillMaxHeight().drawBehind {
        val oval = Size(size.width * 1.5f, size.height * 1.3f)
        drawOval(Color.White.copy(alpha = 0.13f), Offset(if (shown.isForward) size.width * 0.07f else size.width * 0.93f - oval.width, -size.height * 0.15f), oval)
      }, Arrangement.spacedBy(8.dp, Alignment.CenterVertically), Alignment.CenterHorizontally,
    ) {
      Icon(painterResource(R.drawable.ic_force_start), null, Modifier.size(34.dp).graphicsLayer { scaleX = if (shown.isForward) 1f else -1f }, Color.White)
      Text(pluralStringResource(R.plurals.seconds_count, shown.seconds, shown.seconds), color = Color.White, textAlign = TextAlign.Center, style = MaterialTheme.typography.labelLarge.copy(fontFeatureSettings = "tnum"))
    }
    null -> {}
  }
}

@Composable
private fun BoxScope.TopCapsule(icon: Int, content: @Composable () -> Unit) = Row(
  Modifier.align(Alignment.TopCenter).windowInsetsPadding(WindowInsets.safeDrawing).padding(top = 60.dp).glass(null, Color(0xFF2C2D31).copy(alpha = 0.8f), hasShadow = false).heightIn(min = 48.dp).padding(horizontal = 20.dp),
  Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
) {
  Icon(painterResource(icon), null, Modifier.size(24.dp), Color.White)
  content()
}

// Controls

@Composable
private fun TopRow(
  name: String, player: Player?, state: Playback, fills: Boolean, fill: (Boolean) -> Unit, lock: () -> Unit, touched: () -> Unit, shrink: () -> Unit, close: () -> Unit, modifier: Modifier,
) = Row(modifier.fillMaxWidth(), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
  val context = LocalContext.current
  GlassButton(R.drawable.ic_expand_more, stringResource(R.string.close), 44.dp, tint = clearGlass, act = close)
  Text(name, Modifier.weight(1f), Color.White, textAlign = TextAlign.Center, style = MaterialTheme.typography.titleMedium, maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
  if (!state.isAudio && context.packageManager.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE)) GlassButton(R.drawable.ic_pip, stringResource(R.string.picture_in_picture), 44.dp, tint = clearGlass, act = shrink)
  Options(player, state, fills, fill, lock, touched)
}

/** Everything that isn't needed all the time. */
@OptIn(UnstableApi::class)
@Composable
private fun Options(player: Player?, state: Playback, fills: Boolean, fill: (Boolean) -> Unit, lock: () -> Unit, touched: () -> Unit) {
  val activity = LocalActivity.current
  var isOpen by remember { mutableStateOf(false) }
  /** Speeds and languages take the menu's place. */
  var part by remember { mutableStateOf<Int?>(null) }
  fun close() {
    isOpen = false
    touched()
  }
  Box {
    GlassButton(R.drawable.ic_more, stringResource(R.string.more), 44.dp, tint = clearGlass, turn = 90f) {
      part = null
      isOpen = true
    }
    DropdownMenu(isOpen, ::close) {
      val speed = player?.playbackParameters?.speed ?: 1f
      val languages = player?.currentTracks?.groups.orEmpty().filter { it.type == C.TRACK_TYPE_AUDIO && it.isSupported }
      val subtitles = player?.subtitles().orEmpty()
      when (part) {
        R.string.speed -> {
          MenuTitle(stringResource(R.string.speed))
          listOf(0.5f, 0.75f, 1f, 1.25f, 1.5f, 2f).forEach { choice ->
            MenuItem(null, "${Format.number(choice)}×", abs(speed - choice) < 0.01f) {
              player?.setPlaybackSpeed(choice)
              close()
            }
          }
        }
        R.string.language -> {
          MenuTitle(stringResource(R.string.language))
          languages.forEachIndexed { index, group ->
            MenuItem(null, title(group, index), group.isSelected) {
              player?.run { trackSelectionParameters = trackSelectionParameters.buildUpon().setOverrideForType(TrackSelectionOverride(group.mediaTrackGroup, 0)).build() }
              close()
            }
          }
        }
        R.string.quality -> {
          // What the server that's shown converts to (ServerConversion.kt).
          val conversion = LocalConversion.current
          MenuTitle(stringResource(R.string.quality))
          if (conversion != null) (listOf<String?>(null) + conversion.qualities).forEach { quality ->
            MenuItem(null, qualityName(quality), quality == conversion.playing) {
              if (quality != conversion.playing) conversion.choose(quality)
              close()
            }
          }
        }
        R.string.subtitles -> {
          MenuTitle(stringResource(R.string.subtitles))
          (listOf(null) + subtitles).forEachIndexed { index, group ->
            MenuItem(null, if (group == null) stringResource(R.string.off) else title(group, index - 1), if (group == null) subtitles.none { it.isSelected } else group.isSelected) {
              player?.show(group)
              close()
            }
          }
        }
        else -> {
          MenuItem(R.drawable.ic_speed, stringResource(R.string.speed) + "  ${Format.number(speed)}×") { part = R.string.speed }
          if (languages.size > 1) MenuItem(R.drawable.ic_language, stringResource(R.string.language)) { part = R.string.language }
          if (subtitles.isNotEmpty()) MenuItem(R.drawable.ic_subtitles, stringResource(R.string.subtitles)) { part = R.string.subtitles }
          LocalConversion.current?.takeIf { it.qualities.isNotEmpty() }?.let {
            MenuItem(R.drawable.ic_settings, stringResource(R.string.quality) + "  " + qualityName(it.playing)) { part = R.string.quality }
          }
          MenuLine()
          if (!state.isAudio) MenuItem(R.drawable.ic_fit, stringResource(if (fills) R.string.fit_screen else R.string.fill_screen)) {
            fill(!fills)
            close()
          }
          if (canTurn) MenuItem(R.drawable.ic_fullscreen, stringResource(R.string.rotate)) {
            val isWide = activity?.resources?.configuration?.orientation == Configuration.ORIENTATION_LANDSCAPE
            activity?.requestedOrientation = if (isWide) ActivityInfo.SCREEN_ORIENTATION_SENSOR_PORTRAIT else ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE
            close()
          }
          MenuItem(R.drawable.ic_lock_open, stringResource(R.string.lock_controls)) {
            lock()
            close()
          }
        }
      }
    }
  }
}

/** The track's own name, its language, or its number. */
@OptIn(UnstableApi::class)
internal fun title(group: Tracks.Group, index: Int): String {
  val format = group.getTrackFormat(0)
  return format.label ?: format.language?.let { Locale.forLanguageTag(it).displayName }?.ifBlank { null } ?: (index + 1).toString()
}

@Composable
private fun PlayButtons(player: Player, state: Playback, modifier: Modifier, touched: () -> Unit) {
  val haptics = LocalHaptics.current
  Row(modifier, Arrangement.spacedBy(32.dp), Alignment.CenterVertically) {
    GlassButton(R.drawable.ic_replay_10, stringResource(R.string.seconds_back), 58.dp, tint = clearGlass) {
      player.seekBack()
      touched()
    }
    if (state.isBuffering) Box(Modifier.size(78.dp).glass(null, clearGlass, hasShadow = false), Alignment.Center) { Spinner(Modifier) }
    else GlassButton(if (state.isPlaying) R.drawable.ic_pause else R.drawable.ic_play, stringResource(if (state.isPlaying) R.string.pause else R.string.play), 78.dp, tint = clearGlass) {
      haptics.switched(!state.isPlaying)
      playOrPause(player, state)
      touched()
    }
    GlassButton(R.drawable.ic_forward_10, stringResource(R.string.seconds_forward), 58.dp, tint = clearGlass) {
      player.seekForward()
      touched()
    }
  }
}

/** A line that gets thicker when it's touched. Moving the finger away from it moves through more slowly. */
@Composable
private fun Scrubber(player: Player, state: Playback, touch: FilmTouch, modifier: Modifier, touched: () -> Unit) {
  val haptics = LocalHaptics.current
  val now by rememberUpdatedState(state)
  var isHeld by remember { mutableStateOf(false) }
  val thickness by animateDpAsState(if (isHeld) 16.dp else 8.dp, Springs.light(), label = "line")
  val time = touch.time(state)
  val length = state.duration.coerceAtLeast(1)
  val label = stringResource(R.string.progress)
  val words = Format.duration(time / 1000.0)
  Column(modifier.fillMaxWidth().padding(horizontal = 4.dp), Arrangement.spacedBy(8.dp)) {
    Box(
      Modifier.fillMaxWidth().height(30.dp)
        .semantics {
          contentDescription = label
          stateDescription = words
          progressBarRangeInfo = ProgressBarRangeInfo(time.toFloat(), 0f..length.toFloat())
          setProgress {
            player.seekTo(it.toLong())
            true
          }
        }
        .pointerInput(player) {
          awaitEachGesture {
            val down = awaitFirstDown()
            if (now.duration <= 0) return@awaitEachGesture
            down.consume()
            haptics.lift()
            isHeld = true
            var target = touch.time(now).toDouble()
            touch.scrub = target.toLong()
            while (true) {
              val event = awaitPointerEvent()
              val change = event.changes.firstOrNull { it.id == down.id } ?: break
              if (!change.pressed) break
              // Half as fast for every 80 points away from the line.
              val distance = (abs(change.position.y - down.position.y).toDp().value - 30).coerceAtLeast(0f)
              val whole = now.duration.toDouble()
              val before = target
              target = (target + change.positionChange().x / size.width * whole * 2.0.pow(-distance / 80.0)).coerceIn(0.0, whole)
              change.consume()
              touch.scrub = target.toLong()
              touched()
              // Every twentieth of the whole, and both ends.
              if ((target / whole * 20).toInt() != (before / whole * 20).toInt()) haptics.step()
            }
            touch.goal = target.toLong()
            player.seekTo(target.toLong())
            touch.scrub = null
            isHeld = false
            touched()
          }
        }
        .drawBehind {
          val height = thickness.toPx()
          val top = (size.height - height) / 2
          fun line(part: Float, alpha: Float, least: Float = 0f) =
            drawRoundRect(Color.White.copy(alpha = alpha), Offset(0f, top), Size((size.width * part.coerceIn(0f, 1f)).coerceAtLeast(least), height), CornerRadius(height / 2))
          line(1f, 0.22f)
          if (state.buffered > 0) line(state.buffered.toFloat() / length, 0.3f)
          line(time.toFloat() / length, 1f, height)
        })
    Row(Modifier.fillMaxWidth().clearAndSetSemantics {}, Arrangement.SpaceBetween) {
      val style = MaterialTheme.typography.bodySmall.copy(fontWeight = FontWeight.Medium, fontFeatureSettings = "tnum")
      Text(words, color = Color.White.copy(alpha = 0.85f), style = style)
      Text("−" + Format.duration((state.duration - time).coerceAtLeast(0) / 1000.0), color = Color.White.copy(alpha = 0.85f), style = style)
    }
  }
}

/** Why it isn't playing, and what can be done about that. */
@Composable
private fun Trouble(problem: PlayProblem, address: PlayAddress?, table: Fold?, retry: () -> Unit, close: () -> Unit) {
  Box(Modifier.fillMaxSize().belowFold(table)) {
    Column(Modifier.align(Alignment.Center).widthIn(max = 520.dp).verticalScroll(rememberScrollState()).padding(top = 68.dp)) {
      Empty(stringResource(problem.title), problem.detail.orEmpty(), Modifier.fillMaxWidth(), if (problem.isFormat) R.drawable.ic_movie else R.drawable.ic_warning) {
        ProblemActions(problem, address, retry) { text, act -> Button(act) { Text(text) } }
      }
    }
    GlassButton(R.drawable.ic_expand_more, stringResource(R.string.close), 44.dp, Modifier.align(Alignment.TopStart).padding(horizontal = 16.dp, vertical = 12.dp), clearGlass, act = close)
  }
}
