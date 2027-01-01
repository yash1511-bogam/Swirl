package app.bitrig.swirl.player

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.ActivityInfo
import android.media.AudioManager
import androidx.activity.compose.LocalActivity
import androidx.annotation.OptIn
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.calculateZoom
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.material3.Icon
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.SliderState
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Shadow
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.positionChange
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.boundsInWindow
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalResources
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.core.net.toUri
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import androidx.media3.common.C
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.ui.compose.PlayerSurface
import androidx.media3.ui.compose.modifiers.resizeWithContentScale
import androidx.media3.ui.compose.state.rememberPresentationState
import app.bitrig.swirl.R
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.feel.LocalReduceMotion
import app.bitrig.swirl.feel.sinks
import app.bitrig.swirl.glass.glass
import app.bitrig.swirl.glass.lightsUpWhenTouched
import app.bitrig.swirl.glass.rememberTouchGlow
import app.bitrig.swirl.store.PlayAddress
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.system.Links
import app.bitrig.swirl.ui.parts.DropdownMenu
import app.bitrig.swirl.ui.parts.DropdownMenuItem
import app.bitrig.swirl.ui.parts.Empty
import app.bitrig.swirl.ui.parts.FilledTonalButton
import app.bitrig.swirl.ui.parts.LoadingIndicator
import app.bitrig.swirl.ui.parts.Slider
import app.bitrig.swirl.ui.theme.Fold
import app.bitrig.swirl.ui.theme.LocalFolds
import app.bitrig.swirl.ui.theme.isMaterial
import app.bitrig.swirl.ui.theme.table
import java.io.File
import kotlin.math.abs
import kotlin.math.roundToInt
import kotlinx.coroutines.delay

/** Dark glass over a film. What's behind it can't be captured, so it only tints. */
private val filmGlass = Color(0xFF17181C).copy(alpha = 0.58f)

/** What a finger on the film is doing right now, shown in the middle. */
private data class Hint(val icon: Int, val text: String, val level: Float? = null)

@OptIn(UnstableApi::class)
@Composable
fun PlayerScreen(player: Player?, name: String, problem: PlayProblem?, address: PlayAddress?, isSmall: Boolean, placed: (Rect) -> Unit, retry: () -> Unit, shrink: () -> Unit, close: () -> Unit) {
  var hasControls by remember { mutableStateOf(true) }
  var touches by remember { mutableIntStateOf(0) }
  var fills by remember { mutableStateOf(false) }
  var isLocked by remember { mutableStateOf(false) }
  var hint by remember { mutableStateOf<Hint?>(null) }
  val state = rememberPlayback(player)
  val isMaterial = isMaterial
  val isStill = LocalReduceMotion.current
  val touch = remember { FilmTouch() }

  LaunchedEffect(hasControls, touches, state.isPlaying) {
    if (hasControls && state.isPlaying) {
      delay(3_500)
      hasControls = false
    }
  }
  // Standing like a laptop, the film has the part above the fold for itself, and everything that's touched is below it.
  val table = LocalFolds.current.table?.takeIf { !isSmall }
  val film = if (table != null) Modifier.fillMaxWidth().height(table.start) else Modifier.fillMaxSize()
  Immersive(!hasControls || isSmall || table != null)

  Box(Modifier.fillMaxSize().background(Color.Black)) {
    if (player != null) {
      val presentation = rememberPresentationState(player)
      Box(film.onGloballyPositioned { placed(it.boundsInWindow()) }.then(if (isMaterial) Modifier else Modifier.graphicsLayer { touch.place(this, isStill, touch.pinch) }), Alignment.Center) {
        PlayerSurface(player, Modifier.resizeWithContentScale(if (fills) ContentScale.Crop else ContentScale.Fit, presentation.videoSizeDp))
        if (presentation.coverSurface) Box(Modifier.fillMaxSize().background(Color.Black))
        if (!isSmall) Subtitles(player, Modifier.align(Alignment.BottomCenter))
      }
    }
    if (isSmall) return@Box
    // While the server that's shown begins to convert (ServerConversion.kt).
    if (LocalConversion.current?.isStarting == true) {
      Text(
        stringResource(R.string.converting), Modifier.align(Alignment.BottomCenter).belowFold(table).padding(bottom = 140.dp).semantics { liveRegion = LiveRegionMode.Polite },
        Color.White, style = MaterialTheme.typography.titleMedium)
    }
    if (!isMaterial) return@Box AppleControls(
      player, state, name, problem, address, touch, hasControls || table != null, isLocked, fills, table,
      toggle = {
        hasControls = !hasControls
        touches++
      }, touched = { touches++ }, lock = { isLocked = it }, fill = { fills = it }, retry, shrink, close)
    if (state.isAudio) Box(film, Alignment.Center) { Icon(painterResource(R.drawable.ic_music), null, Modifier.size(120.dp).padding(bottom = 24.dp), Color.White.copy(alpha = 0.35f)) }
    if (player != null) Gestures(player, state, isLocked, { hint = it }, { fills = it }) {
      hasControls = !hasControls
      touches++
    }

    if (problem != null) Problem(problem, address, retry, Modifier.align(Alignment.Center).belowFold(table))
    else if (state.isBuffering) {
      val buffering = stringResource(R.string.buffering)
      Box(film, Alignment.Center) { LoadingIndicator(Modifier.size(72.dp).semantics { contentDescription = buffering }) }
    }
    hint?.let { Box(film, Alignment.Center) { HintCard(it, Modifier) } }

    AnimatedVisibility(hasControls || table != null, enter = fadeIn(), exit = fadeOut()) {
      Box(Modifier.fillMaxSize().belowFold(table).padding(12.dp)) {
        if (isLocked) GlassButton(R.drawable.ic_lock, stringResource(R.string.unlock_controls), 56.dp, Modifier.align(Alignment.BottomCenter)) { isLocked = false }
        else {
          TopBar(name, player, fills, { fills = !fills; touches++ }, { isLocked = true }, shrink, close, Modifier.align(Alignment.TopCenter))
          if (player != null && problem == null) {
            MiddleButtons(player, state, Modifier.align(playAlignment).padding(playRoom(96.dp))) { touches++ }
            SeekBar(player, state, Modifier.align(Alignment.BottomCenter)) { touches++ }
          }
        }
      }
    }
  }
}

/** The room for what's touched: all of it, or what's below the fold of a device that stands like a laptop. */
@Composable
internal fun Modifier.belowFold(table: Fold?): Modifier =
  if (table == null) windowInsetsPadding(WindowInsets.safeDrawing) else padding(top = table.end).windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal + WindowInsetsSides.Bottom))

/**
 * Where the main buttons are: in the middle, unless that's the fold of an open foldable. Then they're in the lower outer corner, within reach
 * of the thumb, and mostly below the film.
 */
internal val playAlignment: Alignment @Composable get() = if (LocalFolds.current.any { it.isUpright }) Alignment.BottomEnd else Alignment.Center

/** How far they are from the edges there. @param below What's below them. */
@Composable
internal fun playRoom(below: Dp): PaddingValues = if (LocalFolds.current.any { it.isUpright }) PaddingValues(end = 16.dp, bottom = below) else PaddingValues()

/** Large screens turn as they're held, whatever an app asks for. */
internal val canTurn @Composable get() = LocalConfiguration.current.smallestScreenWidthDp < 600

/** What the player is doing, looked at a few times a second. */
internal class Playback(val isPlaying: Boolean = false, val isBuffering: Boolean = true, val isEnded: Boolean = false, val isAudio: Boolean = false, val position: Long = 0, val buffered: Long = 0, val duration: Long = 0)

@Composable
private fun rememberPlayback(player: Player?): Playback {
  var state by remember { mutableStateOf(Playback()) }
  LaunchedEffect(player) {
    while (player != null) {
      state = Playback(
        player.playWhenReady && player.playbackState != Player.STATE_ENDED, player.playbackState == Player.STATE_BUFFERING || (player.playbackState == Player.STATE_IDLE && player.playerError == null), player.playbackState == Player.STATE_ENDED,
        player.playbackState == Player.STATE_READY && !player.currentTracks.isTypeSelected(C.TRACK_TYPE_VIDEO), player.currentPosition, player.bufferedPosition, player.duration.coerceAtLeast(0))
      delay(250)
    }
  }
  return state
}

/** Hides the status and navigation bars with the controls. */
@Composable
private fun Immersive(isOn: Boolean) {
  val window = LocalActivity.current?.window ?: return
  LaunchedEffect(isOn) {
    WindowCompat.getInsetsController(window, window.decorView).run {
      systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
      if (isOn) hide(WindowInsetsCompat.Type.systemBars()) else show(WindowInsetsCompat.Type.systemBars())
    }
  }
}

/**
 * Tap for the controls, tap twice at a side to skip ten seconds, hold for double speed. Dragging sideways seeks,
 * up and down changes the brightness on the left and the volume on the right, and pinching fills the screen.
 */
@Composable
private fun Gestures(player: Player, state: Playback, isLocked: Boolean, show: (Hint?) -> Unit, fill: (Boolean) -> Unit, tap: () -> Unit) {
  val haptics = LocalHaptics.current
  val activity = LocalActivity.current
  val audio = LocalContext.current.getSystemService(Context.AUDIO_SERVICE) as AudioManager
  val resources = LocalResources.current
  val duration by rememberUpdatedState(state.duration)
  Box(
    Modifier.fillMaxSize()
      .pointerInput(player, isLocked) {
        detectTapGestures(
          onTap = { tap() },
          onDoubleTap = { at ->
            if (isLocked) return@detectTapGestures
            haptics.select()
            val isBack = at.x < size.width / 2
            if (isBack) player.seekBack() else player.seekForward()
            show(Hint(if (isBack) R.drawable.ic_replay_10 else R.drawable.ic_forward_10, Format.duration(player.currentPosition / 1000.0)))
          },
          onLongPress = {
            if (!isLocked && player.isPlaying) {
              haptics.lift()
              player.setPlaybackSpeed(2f)
              show(Hint(R.drawable.ic_force_start, "2×"))
            }
          },
          onPress = {
            // Not when it became a drag, which shows and hides its own.
            val isOver = tryAwaitRelease()
            if (player.playbackParameters.speed == 2f && !isLocked) {
              player.setPlaybackSpeed(1f)
              haptics.disarmed()
            }
            if (isOver) {
              delay(450)
              show(null)
            }
          })
      }
      .pointerInput(player, isLocked) {
        if (isLocked) return@pointerInput
        awaitEachGesture {
          val down = awaitFirstDown(requireUnconsumed = false)
          var kind = 0 // 1 seeks, 2 is brightness, 3 is volume, 4 pinches
          var moved = Offset.Zero
          var zoom = 1f
          var level = 0f
          var target = 0L
          var step = 0
          while (true) {
            val event = awaitPointerEvent()
            if (event.changes.none { it.pressed }) break
            if (event.changes.count { it.pressed } >= 2) {
              kind = 4
              zoom *= event.calculateZoom()
              event.changes.forEach { it.consume() }
              continue
            }
            val change = event.changes.firstOrNull { it.id == down.id } ?: break
            moved += change.positionChange()
            if (kind == 0 && moved.getDistance() > viewConfiguration.touchSlop * 1.5f) {
              kind = if (abs(moved.x) > abs(moved.y)) 1 else if (down.position.x < size.width / 2) 2 else 3
              level = if (kind == 2) brightness(activity) else audio.getStreamVolume(AudioManager.STREAM_MUSIC).toFloat() / audio.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
              target = player.currentPosition
              moved = Offset.Zero
            }
            if (kind == 0 || kind == 4) continue
            change.consume()
            when (kind) {
              1 -> if (duration > 0) {
                // The whole width is ninety seconds, or all of something shorter.
                target = (player.currentPosition + (moved.x / size.width * minOf(duration, 90_000)).toLong()).coerceIn(0, duration)
                val now = (target / 1000).toInt()
                if (now != step) haptics.step()
                step = now
                show(Hint(if (moved.x < 0) R.drawable.ic_replay_10 else R.drawable.ic_forward_10, Format.duration(target / 1000.0) + " / " + Format.duration(duration / 1000.0), target.toFloat() / duration))
              }
              else -> {
                level = (level - change.positionChange().y / (size.height * 0.7f)).coerceIn(0f, 1f)
                val now = (level * 15).roundToInt()
                if (now != step) haptics.step()
                step = now
                if (kind == 2) activity?.window?.let { window -> window.attributes = window.attributes.apply { screenBrightness = level.coerceAtLeast(0.01f) } }
                else audio.setStreamVolume(AudioManager.STREAM_MUSIC, (level * audio.getStreamMaxVolume(AudioManager.STREAM_MUSIC)).roundToInt(), 0)
                show(Hint(if (kind == 2) R.drawable.ic_brightness else R.drawable.ic_volume, resources.getString(if (kind == 2) R.string.player_brightness else R.string.player_volume), level))
              }
            }
          }
          if (kind == 1 && duration > 0) player.seekTo(target)
          if (kind == 4 && abs(zoom - 1) > 0.08f) {
            haptics.land(0.6f)
            fill(zoom > 1)
          }
          if (kind != 0) show(null)
        }
      })
}

internal fun brightness(activity: Activity?): Float {
  val own = activity?.window?.attributes?.screenBrightness ?: -1f
  if (own >= 0) return own
  return runCatching { android.provider.Settings.System.getInt(activity!!.contentResolver, android.provider.Settings.System.SCREEN_BRIGHTNESS) / 255f }.getOrDefault(0.5f)
}

@Composable
private fun HintCard(hint: Hint, modifier: Modifier) {
  Column(modifier.glass(null, filmGlass.copy(alpha = 0.75f), 28.dp).padding(horizontal = 24.dp, vertical = 16.dp).widthIn(min = 96.dp), Arrangement.spacedBy(8.dp), Alignment.CenterHorizontally) {
    Icon(painterResource(hint.icon), null, Modifier.size(32.dp), Color.White)
    Text(hint.text, color = Color.White, style = MaterialTheme.typography.titleMedium.copy(fontFeatureSettings = "tnum"))
    if (hint.level != null) LinearProgressIndicator({ hint.level }, Modifier.widthIn(max = 150.dp), Color.White, Color.White.copy(alpha = 0.25f), drawStopIndicator = {})
  }
}

/** @param turn How far its icon is turned. */
@Composable
internal fun GlassButton(icon: Int, label: String, size: Dp, modifier: Modifier = Modifier, tint: Color = filmGlass, turn: Float = 0f, act: () -> Unit) {
  val glow = rememberTouchGlow()
  val interaction = remember { MutableInteractionSource() }
  Box(
    modifier.size(size).sinks(interaction, 0.88f).lightsUpWhenTouched(glow).glass(null, tint, glow = glow, hasShadow = false).clickable(interaction, null, role = Role.Button) { act() }.semantics { contentDescription = label },
    Alignment.Center,
  ) { Icon(painterResource(icon), null, Modifier.size(size * 0.5f).rotate(turn), Color.White) }
}

@Composable
private fun TopBar(name: String, player: Player?, fills: Boolean, fill: () -> Unit, lock: () -> Unit, shrink: () -> Unit, close: () -> Unit, modifier: Modifier) {
  var hasSpeeds by remember { mutableStateOf(false) }
  val activity = LocalActivity.current
  BoxWithConstraints(modifier.fillMaxWidth()) {
    // Beside the buttons where there's room for a name, and otherwise under them.
    val isWide = maxWidth >= 560.dp
    if (!isWide) Text(
      name, Modifier.padding(start = 4.dp, end = 4.dp, top = 56.dp), Color.White, style = MaterialTheme.typography.titleMedium.copy(shadow = Shadow(Color.Black, blurRadius = 12f)), maxLines = 2,
      overflow = TextOverflow.Ellipsis)
    Row(Modifier.fillMaxWidth(), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
      GlassButton(R.drawable.ic_close, stringResource(R.string.close), 48.dp, act = close)
      Text(if (isWide) name else "", Modifier.weight(1f).padding(horizontal = 8.dp), Color.White, style = MaterialTheme.typography.titleMedium, maxLines = 1, overflow = TextOverflow.Ellipsis)
      Row(Modifier.glass(null, filmGlass, hasShadow = false), verticalAlignment = Alignment.CenterVertically) {
        Small(R.drawable.ic_speed, stringResource(R.string.playback_speed)) { hasSpeeds = true }
        QualityMenu { label, open -> Small(R.drawable.ic_settings, label, act = open) }
        Box {
          DropdownMenu(hasSpeeds, { hasSpeeds = false }, shape = MaterialTheme.shapes.large) {
            listOf(0.5f, 0.75f, 1f, 1.25f, 1.5f, 2f).forEach { speed ->
              DropdownMenuItem(
                { Text("${Format.number(speed)}×") },
                {
                  // A little less than two, which is what holding a finger down uses.
                  player?.setPlaybackSpeed(if (speed == 2f) 1.999f else speed)
                  hasSpeeds = false
                }, trailingIcon = { if (abs((player?.playbackParameters?.speed ?: 1f) - speed) < 0.01f) Icon(painterResource(R.drawable.ic_check), stringResource(R.string.on)) })
            }
          }
        }
        val subtitles = player?.subtitles().orEmpty()
        if (player != null && subtitles.isNotEmpty()) Box {
          var isChoosing by remember { mutableStateOf(false) }
          Small(R.drawable.ic_subtitles, stringResource(R.string.subtitles)) { isChoosing = true }
          DropdownMenu(isChoosing, { isChoosing = false }, shape = MaterialTheme.shapes.large) {
            (listOf(null) + subtitles).forEachIndexed { index, group ->
              DropdownMenuItem(
                { Text(if (group == null) stringResource(R.string.off) else title(group, index - 1)) },
                {
                  player.show(group)
                  isChoosing = false
                }, trailingIcon = { if (if (group == null) subtitles.none { it.isSelected } else group.isSelected) Icon(painterResource(R.drawable.ic_check), stringResource(R.string.on)) })
            }
          }
        }
        Small(R.drawable.ic_fit, stringResource(R.string.fit_or_fill), fills, fill)
        if (canTurn) Small(R.drawable.ic_fullscreen, stringResource(R.string.rotate)) {
          val isWide = activity?.resources?.configuration?.orientation == android.content.res.Configuration.ORIENTATION_LANDSCAPE
          activity?.requestedOrientation = if (isWide) ActivityInfo.SCREEN_ORIENTATION_SENSOR_PORTRAIT else ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE
        }
        Small(R.drawable.ic_lock_open, stringResource(R.string.lock_controls), act = lock)
        Small(R.drawable.ic_pip, stringResource(R.string.picture_in_picture), act = shrink)
      }
    }
  }
}

@Composable
private fun Small(icon: Int, label: String, isOn: Boolean = false, act: () -> Unit) {
  Box(
    Modifier.size(48.dp).clickable(remember { MutableInteractionSource() }, null, role = Role.Button) { act() }.semantics { contentDescription = label },
    Alignment.Center,
  ) { Icon(painterResource(icon), null, Modifier.size(24.dp), if (isOn) MaterialTheme.colorScheme.primary else Color.White) }
}

@Composable
private fun MiddleButtons(player: Player, state: Playback, modifier: Modifier, touched: () -> Unit) {
  val haptics = LocalHaptics.current
  Row(modifier, Arrangement.spacedBy(24.dp), Alignment.CenterVertically) {
    GlassButton(R.drawable.ic_replay_10, stringResource(R.string.seconds_back), 60.dp) { player.seekBack(); touched() }
    GlassButton(if (state.isPlaying) R.drawable.ic_pause else R.drawable.ic_play, stringResource(if (state.isPlaying) R.string.pause else R.string.play), 84.dp, Modifier.graphicsLayer { alpha = if (state.isBuffering) 0f else 1f }) {
      haptics.switched(!state.isPlaying)
      if (state.isEnded) player.seekTo(0)
      if (state.isPlaying) player.pause() else player.play()
      touched()
    }
    GlassButton(R.drawable.ic_forward_10, stringResource(R.string.seconds_forward), 60.dp) { player.seekForward(); touched() }
  }
}

@Composable
private fun SeekBar(player: Player, state: Playback, modifier: Modifier, touched: () -> Unit) {
  val haptics = LocalHaptics.current
  var dragged by remember { mutableStateOf<Float?>(null) }
  /** Where it was just let go, until the player has got there. */
  var goal by remember { mutableLongStateOf(-1) }
  var step by remember { mutableFloatStateOf(0f) }
  LaunchedEffect(state) { if (goal >= 0 && abs(state.position - goal) < 1_500) goal = -1 }
  val length = state.duration.toFloat().coerceAtLeast(1f)
  val shown = dragged ?: if (goal >= 0) goal.toFloat() else state.position.toFloat()
  val label = stringResource(R.string.progress)
  Row(modifier.fillMaxWidth().widthIn(max = 900.dp).height(60.dp).glass(null, filmGlass, hasShadow = false).padding(horizontal = 16.dp), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
    val style = MaterialTheme.typography.labelLarge.copy(fontFeatureSettings = "tnum")
    Text(Format.duration(shown / 1000.0), color = Color.White, style = style)
    val slider = remember(length) { SliderState(0f, 0, 0f..length) }
    LaunchedEffect(shown, slider) { slider.value = shown.coerceIn(0f, length) }
    Slider(
      slider,
      {
        dragged = it
        touched()
        val now = (it / length * 40).toInt().toFloat()
        if (now != step) haptics.step()
        step = now
      },
      Modifier.weight(1f).semantics { contentDescription = label },
      onValueChangeFinished = {
        dragged?.let {
          goal = it.toLong()
          player.seekTo(goal)
        }
        dragged = null
      }, isOnFilm = true)
    Text(if (state.duration > 0) "−" + Format.duration((length - shown).coerceAtLeast(0f) / 1000.0) else "", color = Color.White, style = style)
  }
}

@Composable
private fun Problem(problem: PlayProblem, address: PlayAddress?, retry: () -> Unit, modifier: Modifier) {
  Box(modifier.glass(null, filmGlass.copy(alpha = 0.8f), 32.dp).widthIn(max = 420.dp)) {
    Empty(stringResource(problem.title), problem.detail.orEmpty(), icon = R.drawable.ic_movie) {
      ProblemActions(problem, address, retry) { text, act -> FilledTonalButton(act) { Text(text) } }
    }
  }
}

/** Another app may play what this one can't. Anything else is worth another try. */
@Composable
internal fun ProblemActions(problem: PlayProblem, address: PlayAddress?, retry: () -> Unit, button: @Composable (text: String, act: () -> Unit) -> Unit) {
  val context = LocalContext.current
  val conversion = LocalConversion.current
  if (problem.canConvert && conversion != null && conversion.qualities.isNotEmpty()) ConvertActions(conversion, button)
  else if (problem.isFormat && address != null) {
    button(stringResource(R.string.play_elsewhere)) {
      if (address.url.startsWith("/")) Folders.openWith(context, File(address.url))
      else Folders.start(context, Intent.createChooser(Intent(Intent.ACTION_VIEW).setDataAndType(address.url.toUri(), address.type ?: "video/*"), null))
    }
    if (!address.url.startsWith("/")) button(stringResource(R.string.copy_stream)) { Links.copy(context, address.url) }
  } else button(stringResource(R.string.try_again), retry)
}
