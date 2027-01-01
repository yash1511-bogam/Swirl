package app.bitrig.swirl.player

import android.app.PendingIntent
import android.content.Intent
import androidx.annotation.OptIn
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.session.DefaultMediaNotificationProvider
import androidx.media3.session.MediaSession
import androidx.media3.session.MediaSessionService
import app.bitrig.swirl.R
import app.bitrig.swirl.service.Channels
import app.bitrig.swirl.store.Swirl
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.launch

/** Holds the player, so that sound goes on when the screen is off or another app is open. */
@OptIn(UnstableApi::class)
class PlaybackService : MediaSessionService() {
  private var session: MediaSession? = null
  private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

  override fun onCreate() {
    super.onCreate()
    // What's being played may come from the engine, piece by piece.
    Swirl.get(this).hold("player")
    // Files are read as they are, streams of the server that's shown through its connection (ServerStreams.kt), and everything
    // from a web address the way the route says for playing from the web.
    val sources = DefaultDataSource.Factory(this, ServerStreams.Factory(this, RoutedDataSource.Factory(this)))
    val player = ExoPlayer.Builder(this)
      .setMediaSourceFactory(DefaultMediaSourceFactory(sources))
      .setAudioAttributes(AudioAttributes.Builder().setUsage(C.USAGE_MEDIA).setContentType(C.AUDIO_CONTENT_TYPE_MOVIE).build(), true)
      .setHandleAudioBecomingNoisy(true)
      .setWakeMode(C.WAKE_MODE_NETWORK)
      .setSeekBackIncrementMs(10_000).setSeekForwardIncrementMs(10_000)
      // A torrent can't always keep up, so it takes what it can get while it can.
      .setLoadControl(DefaultLoadControl.Builder().setBufferDurationsMs(20_000, 90_000, 1_500, 4_000).build())
      .build()
    session = MediaSession.Builder(this, player).setSessionActivity(open()).build()
    setMediaNotificationProvider(
      DefaultMediaNotificationProvider.Builder(this).setChannelId(Channels.PLAYBACK).setChannelName(R.string.channel_playback).build().apply { setSmallIcon(R.drawable.ic_notification) })
    scope.launch { watch(player) }
  }

  /** Ends with what it plays. Otherwise a deleted film goes on, and can be started again from the notification. */
  private suspend fun watch(player: Player) {
    val swirl = Swirl.get(this)
    // Files can also be deleted by other apps, which nobody says anything about.
    val ticks = flow { while (true) { emit(Unit); delay(1_000) } }
    combine(swirl.playing, swirl.transfers.state, swirl.media.items, swirl.cloud.state, ticks) { playing, _, _, _, _ -> playing }.collect {
      if (it == null || !it.isGone(swirl)) return@collect
      player.stop()
      player.clearMediaItems()
      swirl.playing.value = null
      stopSelf()
    }
  }

  /** Goes back to the player that's already open. */
  private fun open() = PendingIntent.getActivity(
    this, 0, Intent(this, PlayerActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP), PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)

  override fun onGetSession(controllerInfo: MediaSession.ControllerInfo) = session

  /** Swiping the app away stops it, unless it's playing. */
  override fun onTaskRemoved(rootIntent: Intent?) {
    if (session?.player?.playWhenReady != true) stopSelf()
  }

  override fun onDestroy() {
    scope.cancel()
    Swirl.get(this).playing.value = null
    session?.run {
      player.release()
      release()
    }
    session = null
    Swirl.get(this).release("player")
    super.onDestroy()
  }
}
