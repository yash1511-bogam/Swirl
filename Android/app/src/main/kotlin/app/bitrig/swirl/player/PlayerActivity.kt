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
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.geometry.Rect as Place
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.lifecycleScope
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.VideoSize
import androidx.media3.session.MediaController
import androidx.media3.session.SessionToken
import app.bitrig.swirl.R
import app.bitrig.swirl.store.PlayAddress
import app.bitrig.swirl.store.Swirl
import app.bitrig.swirl.system.Languages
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
        PlayerScreen(player, request?.name.orEmpty(), problem, address, isSmall, { place = it }, { problem = null; hasRetried = false; load() }, ::shrink, ::finish)
      }
    }
  }

  /** What a keyboard does everywhere else, too, if nothing on the screen wanted it. */
  override fun onKeyDown(key: Int, event: KeyEvent): Boolean {
    val player = player ?: return super.onKeyDown(key, event)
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
    load()
  }

  private fun load() {
    val wanted = request ?: return
    val player = player ?: return
    lifecycleScope.launch {
      try {
        val found = swirl.withEngine("player-start") { wanted.address(this) }
        if (found == null) {
          problem = PlayProblem(R.string.cant_play_yet, null)
          return@launch
        }
        address = found
        swirl.playing.value = Playing(wanted, found)
        val position = if (hasRetried) player.currentPosition else 0
        player.setMediaItem(
          MediaItem.Builder().setMediaId(wanted.toString()).setUri(found.uri()).setMimeType(found.type.takeIf { it != "video/mp4" })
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
      if (!isFormat && !hasRetried) {
        hasRetried = true
        return load()
      }
      problem = if (isFormat) PlayProblem(R.string.cant_play_format, getString(R.string.cant_play_detail), true) else PlayProblem(R.string.playback_stopped, error.localizedMessage)
    }

    override fun onIsPlayingChanged(isPlaying: Boolean) {
      if (isPlaying) problem = null
      val stays = isPlaying && swirl.prefs.values.keepsScreenOnWhilePlaying
      if (stays) window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON) else window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
      updateSmallWindow()
    }

    override fun onVideoSizeChanged(videoSize: VideoSize) = updateSmallWindow()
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
    // Whatever the engine gives out, piece by piece.
    if (request?.cloud != null || request?.media != null) address?.let { if (it.url.startsWith("http://127.0.0.1")) swirl.cloud.stopPlaying(it.url) }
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

/** @property isFormat Whether another app may be able to play it. */
data class PlayProblem(val title: Int, val detail: String?, val isFormat: Boolean = false)
