package app.bitrig.swirl.player

import android.app.PictureInPictureParams
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.graphics.Rect
import android.os.Build
import android.os.Bundle
import android.util.Rational
import android.view.KeyEvent
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.SystemBarStyle
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.geometry.Rect as Place
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.lifecycleScope
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.common.MimeTypes
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.VideoSize
import androidx.media3.session.MediaController
import androidx.media3.session.SessionToken
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.TrafficKind
import app.bitrig.swirl.store.PlayAddress
import app.bitrig.swirl.store.Swirl
import app.bitrig.swirl.system.Languages
import app.bitrig.swirl.system.RoutedHttp
import app.bitrig.swirl.ui.theme.SwirlTheme
import com.google.common.util.concurrent.ListenableFuture
import com.google.common.util.concurrent.MoreExecutors
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

/** Plays films and music full screen, in a small window over other apps, and in the background. */
class PlayerActivity : ComponentActivity() {
  private val swirl by lazy { Swirl.get(this) }
  private var connection: ListenableFuture<MediaController>? = null
  private var player by mutableStateOf<Player?>(null)
  private var request by mutableStateOf<PlayRequest?>(null)
  private var address by mutableStateOf<PlayAddress?>(null)
  private var problem by mutableStateOf<PlayProblem?>(null)
  private var isSmall by mutableStateOf(false)
  /** Where the film is: all of the window, or the part above the fold of a device that stands like a laptop. */
  private var place = Place.Zero
  /** An address from an earlier lookup may have expired, so the first failure asks for a new one. */
  private var hasRetried = false
  /** What the server that's shown converts to, what plays converted now, and the player as the screens see it then (ServerConversion.kt). */
  private var qualities by mutableStateOf<List<String>>(emptyList())
  private var converted by mutableStateOf<ConvertedAddress?>(null)
  private var shown by mutableStateOf<Player?>(null)
  private var isConverting by mutableStateOf(false)
  /** The quality that was chosen, which a new start keeps, or null for the file as it is. */
  private var convertsTo: String? = null
  private var lastRestart = 0L

  override fun attachBaseContext(base: Context) = super.attachBaseContext(Languages.wrap(base))

  override fun onCreate(savedInstanceState: Bundle?) {
    super.onCreate(savedInstanceState)
    enableEdgeToEdge(SystemBarStyle.dark(0), SystemBarStyle.dark(0))
    request = PlayRequest.read(intent)
    connection = MediaController.Builder(this, SessionToken(this, ComponentName(this, PlaybackService::class.java))).buildAsync().also { future ->
      future.addListener({
        val controller = runCatching { future.get() }.getOrNull() ?: return@addListener
        controller.addListener(events)
        player = controller
        // Coming back from the notification finds it as it was.
        if (request != null && controller.currentMediaItem?.mediaId != request.toString()) load()
      }, MoreExecutors.directExecutor())
    }
    // What it plays was deleted. A small window over other apps closes too.
    lifecycleScope.launch {
      var last: Playing? = null
      swirl.playing.collect {
        if (it == null && last?.request == request) finishAndRemoveTask()
        last = it
      }
    }
    setContent {
      val prefs by swirl.prefs.state.collectAsStateWithLifecycle()
      SwirlTheme(prefs, "dark", { swirl.prefs.values.haptics }) {
        val choice = ConversionChoice(qualities, converted?.quality, ServerConversions.usual(qualities, false), isConverting, ::choose).takeIf { qualities.isNotEmpty() }
        CompositionLocalProvider(LocalConversion provides choice) {
          PlayerScreen(shown ?: player, request?.name.orEmpty(), problem, address, isSmall, { place = it }, { problem = null; hasRetried = false; load() }, ::shrink, ::finish)
        }
      }
    }
  }

  /** What a keyboard does everywhere else, too, if nothing on the screen wanted it. */
  override fun onKeyDown(key: Int, event: KeyEvent): Boolean {
    // While the server converts, the film's own time, which may start the server again elsewhere (ServerConversion.kt).
    val player = shown ?: player ?: return super.onKeyDown(key, event)
    when (key) {
      KeyEvent.KEYCODE_SPACE, KeyEvent.KEYCODE_K -> if (event.repeatCount == 0) { if (player.isPlaying) player.pause() else player.play() }
      KeyEvent.KEYCODE_DPAD_LEFT, KeyEvent.KEYCODE_J -> player.seekBack()
      KeyEvent.KEYCODE_DPAD_RIGHT, KeyEvent.KEYCODE_L -> player.seekForward()
      KeyEvent.KEYCODE_ESCAPE -> finish()
      else -> return super.onKeyDown(key, event)
    }
    return true
  }

  override fun onNewIntent(intent: Intent) {
    super.onNewIntent(intent)
    val new = PlayRequest.read(intent) ?: return
    if (new == request) return
    stopStream()
    request = new
    problem = null
    hasRetried = false
    qualities = emptyList()
    converted = null
    shown = null
    convertsTo = null
    load()
  }

  private fun load() {
    val wanted = request ?: return
    val player = player ?: return
    convertsTo?.let { quality -> return convert(quality, if (hasRetried) (shown ?: player).currentPosition else 0) }
    converted = null
    shown = null
    lifecycleScope.launch {
      try {
        val found = swirl.withEngine("player-start") { wanted.address(this) }
        if (found == null) {
          problem = PlayProblem(R.string.cant_play_yet, null)
          return@launch
        }
        // From the web, it only plays the way the privacy settings choose, and they may say why it can't now. A stream of the server
        // that's shown comes through its connection, which keeps to remote control's way (ServerStreams.kt).
        val isStream = ServerStreams.isStream(found.url)
        if (!isStream && !RoutedHttp.isOnThisDevice(found.url)) {
          RoutedHttp.whyNot(this@PlayerActivity, TrafficKind.Playback)?.let { why ->
            problem = PlayProblem(R.string.cant_play_yet, why)
            return@launch
          }
        }
        if (isStream) {
          ServerStreams.remember(found.url)
          // What the server converts to, for when this phone can't play it as it is, or a smaller quality suits the line better.
          if (qualities.isEmpty()) qualities = ServerConversions.qualities(swirl)
        }
        address = found
        swirl.playing.value = Playing(wanted, found)
        val position = if (hasRetried) player.currentPosition else 0
        player.setMediaItem(
          MediaItem.Builder().setMediaId(wanted.toString()).setUri(found.uri()).setMimeType(playerType(found.type))
            .setMediaMetadata(MediaMetadata.Builder().setTitle(wanted.name).build()).build(), position)
        player.prepare()
        player.play()
      } catch (e: CancellationException) {
        throw e
      } catch (e: Exception) {
        problem = PlayProblem(R.string.cant_play_yet, e.localizedMessage)
      }
    }
  }

  private val events = object : Player.Listener {
    override fun onPlayerError(error: PlaybackException) {
      val isFormat = error.errorCode in 3000..4999
      // A conversion that stopped, such as at a part the server let go of after seeking far back, converts again from there, once.
      val quality = converted?.quality
      if (quality != null && System.currentTimeMillis() - lastRestart > 15_000) {
        lastRestart = System.currentTimeMillis()
        return convert(quality, shown?.currentPosition ?: 0)
      }
      if (!isFormat && !hasRetried) {
        hasRetried = true
        return load()
      }
      val isServers = address?.let { ServerStreams.isStream(it.url) } == true
      problem = when {
        quality != null -> PlayProblem(R.string.playback_stopped, error.localizedMessage)
        isFormat && isServers && qualities.isNotEmpty() -> PlayProblem(R.string.cant_play_format, getString(R.string.server_can_convert), canConvert = true)
        // Another app can't read the server's stream, so only the server could help.
        isFormat && isServers -> PlayProblem(R.string.cant_play_format, getString(R.string.server_cant_convert))
        isFormat -> PlayProblem(R.string.cant_play_format, getString(R.string.cant_play_detail), true)
        else -> PlayProblem(R.string.playback_stopped, error.localizedMessage)
      }
    }

    override fun onIsPlayingChanged(isPlaying: Boolean) {
      if (isPlaying) problem = null
      val stays = isPlaying && swirl.prefs.values.keepsScreenOnWhilePlaying
      if (stays) window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON) else window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
      updateSmallWindow()
    }

    override fun onVideoSizeChanged(videoSize: VideoSize) = updateSmallWindow()
  }

  // Converting on the server

  /** A quality from the server, from where it plays now, or the file as it is again with null. */
  private fun choose(quality: String?) {
    val position = (shown ?: player)?.currentPosition ?: 0
    convertsTo = quality
    if (quality == null) {
      stopStream()
      problem = null
      hasRetried = false
      return load()
    }
    convert(quality, position)
  }

  /** Plays what the server converts from a point of the film, in milliseconds, after letting go of what played before. */
  private fun convert(quality: String, from: Long) {
    val wanted = request ?: return
    val player = player ?: return
    player.pause()
    isConverting = true
    problem = null
    lifecycleScope.launch {
      try {
        val made = swirl.withEngine("player-convert") { wanted.converted(this, quality, from) }
        if (made == null) {
          problem = PlayProblem(R.string.playback_stopped, getString(R.string.server_cant_convert))
          return@launch
        }
        stopStream()
        ServerStreams.remember(made.address.url)
        address = made.address
        converted = made
        swirl.playing.value = Playing(wanted, made.address)
        player.setMediaItem(
          MediaItem.Builder().setMediaId(wanted.toString()).setUri(made.address.uri()).setMimeType(MimeTypes.APPLICATION_M3U8)
            .setMediaMetadata(MediaMetadata.Builder().setTitle(wanted.name).build()).build())
        player.prepare()
        player.play()
        shown = ConvertedPlayer(player, made.start, made.length) { target -> convert(quality, target) }
      } catch (e: CancellationException) {
        throw e
      } catch (e: Exception) {
        problem = PlayProblem(R.string.playback_stopped, e.localizedMessage)
      } finally {
        isConverting = false
      }
    }
  }

  // The small window

  private val canShrink get() = packageManager.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE)

  private fun smallWindow(): PictureInPictureParams {
    val size = player?.videoSize ?: VideoSize.UNKNOWN
    // Android allows shapes between 1:2.39 and 2.39:1.
    val shape = if (size.width > 0 && size.height > 0) (size.width.toFloat() / size.height).coerceIn(0.42f, 2.38f) else 16f / 9
    val builder = PictureInPictureParams.Builder().setAspectRatio(Rational((shape * 1000).toInt(), 1000))
    if (Build.VERSION.SDK_INT >= 31) builder.setAutoEnterEnabled(player?.isPlaying == true && size.width > 0).setSeamlessResizeEnabled(true)
    if (Build.VERSION.SDK_INT >= 33) builder.setTitle(request?.name)
    // Where the film is now, so that it shrinks from there.
    if (place.width > 0) {
      val width = minOf(place.width, place.height * shape)
      val height = width / shape
      val middle = place.center
      builder.setSourceRectHint(Rect((middle.x - width / 2).toInt(), (middle.y - height / 2).toInt(), (middle.x + width / 2).toInt(), (middle.y + height / 2).toInt()))
    }
    return builder.build()
  }

  private fun updateSmallWindow() {
    if (canShrink) setPictureInPictureParams(smallWindow())
  }

  private fun shrink() {
    if (canShrink) enterPictureInPictureMode(smallWindow())
  }

  override fun onUserLeaveHint() {
    super.onUserLeaveHint()
    if (Build.VERSION.SDK_INT < 31 && player?.isPlaying == true && (player?.videoSize?.width ?: 0) > 0) shrink()
  }

  override fun onPictureInPictureModeChanged(isInPictureInPictureMode: Boolean, newConfig: Configuration) {
    super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
    isSmall = isInPictureInPictureMode
  }

  // Leaving

  private fun stopStream() {
    // Whatever the engine gives out, piece by piece, and a stream of a server, which lets go there of what it opened.
    address?.let {
      val isEngines = (request?.cloud != null || request?.media != null) && it.url.startsWith("http://127.0.0.1")
      if (isEngines || ServerStreams.isStream(it.url)) swirl.cloud.stopPlaying(it.url)
    }
    address = null
  }

  override fun onStop() {
    super.onStop()
    // A film nobody sees any more pauses. Music goes on.
    if (!isFinishing && !isChangingConfigurations && (player?.videoSize?.width ?: 0) > 0) player?.pause()
  }

  override fun onDestroy() {
    if (isFinishing) {
      player?.run {
        stop()
        clearMediaItems()
      }
      swirl.playing.value = null
      stopStream()
    }
    player?.removeListener(events)
    connection?.let(MediaController::releaseFuture)
    super.onDestroy()
  }

  companion object {
    fun open(context: Context, request: PlayRequest) = context.startActivity(request.write(Intent(context, PlayerActivity::class.java)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
  }
}

/** What the player is told a file is: playlists by the name Media3 knows them by, and nothing for MP4, which it finds out itself. */
private fun playerType(type: String?): String? = when {
  type == null || type == "video/mp4" -> null
  type.equals("application/vnd.apple.mpegurl", ignoreCase = true) -> MimeTypes.APPLICATION_M3U8
  else -> type
}

/**
 * @property isFormat Whether another app may be able to play it.
 * @property canConvert Whether the server that's shown can convert it for this phone (ServerConversion.kt).
 */
data class PlayProblem(val title: Int, val detail: String?, val isFormat: Boolean = false, val canConvert: Boolean = false)
