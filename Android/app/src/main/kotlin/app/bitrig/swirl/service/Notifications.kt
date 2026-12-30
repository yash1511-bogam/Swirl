package app.bitrig.swirl.service

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.Canvas
import android.media.AudioAttributes
import android.os.Build
import android.view.View
import androidx.compose.ui.graphics.asAndroidBitmap
import androidx.compose.ui.graphics.toArgb
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import androidx.core.graphics.createBitmap
import androidx.core.graphics.drawable.IconCompat
import androidx.core.net.toUri
import app.bitrig.swirl.MainActivity
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.Activity
import app.bitrig.swirl.engine.MediaItem
import app.bitrig.swirl.engine.Torrent
import app.bitrig.swirl.engine.Upload
import app.bitrig.swirl.player.PlayRequest
import app.bitrig.swirl.player.PlayerActivity
import app.bitrig.swirl.store.Ending
import app.bitrig.swirl.store.Swirl
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.system.Languages
import app.bitrig.swirl.system.Thumbnails
import app.bitrig.swirl.ui.Actions
import app.bitrig.swirl.ui.parts.ArrowArtwork
import app.bitrig.swirl.ui.parts.fillingIcon
import app.bitrig.swirl.ui.parts.isPlayable
import app.bitrig.swirl.ui.transfers.Moving
import java.io.File

/** Kinds of notifications, which the person can change one by one in Android's settings. */
object Channels {
  const val PROGRESS = "progress"
  const val FINISHED = "finished"
  /** Finished downloads when the sound is turned off: a channel's own sound can't be changed later. */
  const val FINISHED_QUIET = "finished-quiet"
  const val FAILED = "failed"
  const val PLAYBACK = "playback"

  fun make(context: Context) {
    val words = Languages.wrap(context)
    val sound = AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_NOTIFICATION).setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION).build()
    fun channel(id: String, name: Int, importance: Int, change: NotificationChannel.() -> Unit = {}) = NotificationChannel(id, words.getString(name), importance).apply(change)
    context.getSystemService(NotificationManager::class.java).createNotificationChannels(listOf(
      channel(PROGRESS, R.string.channel_progress, NotificationManager.IMPORTANCE_DEFAULT) {
        // Silent, but not one of the "silent" ones, which the lock screen leaves out.
        setSound(null, null)
        enableVibration(false)
        description = words.getString(R.string.channel_progress_detail)
        setShowBadge(false)
      },
      channel(FINISHED, R.string.channel_finished, NotificationManager.IMPORTANCE_DEFAULT) { setSound(android.provider.Settings.System.DEFAULT_NOTIFICATION_URI, sound) },
      channel(FINISHED_QUIET, R.string.channel_finished_quiet, NotificationManager.IMPORTANCE_LOW),
      channel(FAILED, R.string.channel_failed, NotificationManager.IMPORTANCE_DEFAULT),
      channel(PLAYBACK, R.string.channel_playback, NotificationManager.IMPORTANCE_LOW) { setShowBadge(false) }))
  }
}

/** Says when something finished or stopped, with what can be done about it. */
class Notifier(private val context: Context, private val swirl: Swirl) {
  private val manager = NotificationManagerCompat.from(context)
  private val words get() = Languages.wrap(context)

  suspend fun finished(ending: Ending) {
    if (!swirl.settings.values.notifyOnCompletion) return
    val item = ending.media
    val file = item?.file?.let(::File) ?: if (item == null) file(ending.id) else null
    val torrent = swirl.transfers.find(ending.id)
    val isCloud = item?.cloud != null || torrent?.destination != null
    val builder = NotificationCompat.Builder(context, if (swirl.settings.values.playCompletionSound) Channels.FINISHED else Channels.FINISHED_QUIET)
      .setSmallIcon(R.drawable.ic_notification).setColor(context.getColor(R.color.swirl_blue)).setContentTitle(words.getString(R.string.download_complete)).setContentText(ending.name)
      .setCategory(NotificationCompat.CATEGORY_STATUS).setAutoCancel(true).setGroup(Channels.FINISHED).setNumber(1)
      .setContentIntent(open(if (item != null) Actions.SHOW_MEDIA else Actions.SHOW_TRANSFER, ending.id))
    val size = item?.totalBytes ?: torrent?.wantedSize
    if (size != null && size > 0) builder.setSubText(Format.bytes(size))
    picture(item, file)?.let { builder.setLargeIcon(it).setStyle(NotificationCompat.BigPictureStyle().bigPicture(it).bigLargeIcon(null as Bitmap?)) }

    val play = when {
      item != null -> PlayRequest.media(item.id, item.title)
      torrent != null && !isCloud -> playable(ending.id)
      else -> null
    }
    if (play != null) builder.addAction(0, words.getString(R.string.play), activity(play.write(Intent(context, PlayerActivity::class.java)), "play${ending.id}"))
    if (isCloud || file == null || play == null) builder.addAction(0, words.getString(R.string.open), open(if (item != null) Actions.SHOW_MEDIA else Actions.SHOW_TRANSFER, ending.id))
    if (!isCloud && file != null && file.isFile) builder.addAction(0, words.getString(R.string.share), activity(Folders.shareIntent(context, listOf(file)), "share${ending.id}"))
    post(ending.id.hashCode(), builder.build())
    // One line for all of them, once there are several.
    post(SUMMARY, NotificationCompat.Builder(context, Channels.FINISHED_QUIET).setSmallIcon(R.drawable.ic_notification).setColor(context.getColor(R.color.swirl_blue))
      .setGroup(Channels.FINISHED).setGroupSummary(true).setAutoCancel(true).setGroupAlertBehavior(NotificationCompat.GROUP_ALERT_CHILDREN).setContentIntent(open(Intent.ACTION_MAIN, "")).build())
  }

  fun failed(ending: Ending) {
    if (!swirl.settings.values.notifyOnErrors) return
    val action = if (ending.isMedia) Actions.SHOW_MEDIA else Actions.SHOW_TRANSFER
    post(
      ending.id.hashCode(),
      NotificationCompat.Builder(context, Channels.FAILED).setSmallIcon(R.drawable.ic_notification).setColor(context.getColor(R.color.swirl_blue))
        .setContentTitle(words.getString(R.string.transfer_failed)).setContentText(ending.name).setSubText(null)
        .setStyle(NotificationCompat.BigTextStyle().bigText("${ending.name}\n${ending.message.orEmpty()}")).setCategory(NotificationCompat.CATEGORY_ERROR).setAutoCancel(true)
        .setContentIntent(open(action, ending.id))
        .addAction(0, words.getString(R.string.try_again), CommandReceiver.intent(context, if (ending.isMedia) Command.ResumeMedia else Command.Resume, ending.id, notification = ending.id.hashCode())).build())
  }

  /** Takes away what was said about downloads that aren't there any more: there's nothing left to play, open or share. */
  fun tidy(ids: Set<String>) {
    val left = ids.mapTo(HashSet()) { it.hashCode() }
    val shown = context.getSystemService(NotificationManager::class.java).activeNotifications
      .filter { it.id != SUMMARY && it.notification.channelId in setOf(Channels.FINISHED, Channels.FINISHED_QUIET, Channels.FAILED) }
    shown.forEach { if (it.id !in left) manager.cancel(it.id) }
    if (shown.none { it.id in left }) manager.cancel(SUMMARY)
  }

  private companion object {
    /** The line for all of them. */
    const val SUMMARY = 1
  }

  private suspend fun file(id: String): File? {
    val details = runCatching { swirl.transfers.details(id) }.getOrNull() ?: return null
    if (details.snapshot.destination != null) return null
    return details.contentUrl?.let { File(if (it.startsWith("file:")) it.toUri().path!! else it) }?.takeIf { it.exists() }
  }

  /** The largest film or song in a torrent. */
  private suspend fun playable(id: String): PlayRequest? = runCatching { swirl.transfers.details(id) }.getOrNull()
    ?.files?.filter { it.priority != 0 && isPlayable(it.name) }?.maxByOrNull { it.length }?.let { PlayRequest.torrent(id, it.index, it.name) }

  private suspend fun picture(item: MediaItem?, file: File?): Bitmap? = Thumbnails.load(context, item?.thumbnail, file?.takeIf { it.isFile && isPlayable(it.name) }?.path)

  private fun open(action: String, id: String) = activity(Intent(context, MainActivity::class.java).setAction(action).putExtra(Actions.ID, id), action + id)

  private fun activity(intent: Intent, key: String) = PendingIntent.getActivity(context, key.hashCode(), intent, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)

  private fun post(id: Int, notification: Notification) {
    if (Build.VERSION.SDK_INT >= 33 && ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) return
    manager.notify(id, notification)
  }
}

/** The notification that's there while something moves: a live update where Android has them. */
object LiveUpdate {
  const val ID = 7
  const val PAUSED = 8

  data class State(val torrents: List<Torrent>, val media: List<MediaItem>, val download: Double, val upload: Double, val waiting: Int? = null, val isHeld: Boolean = false, val uploads: List<Upload> = emptyList()) {
    /** The same as in the app's overview, so that both say the same. */
    val moving = Moving.of(torrents, media)
    val isMoving = torrents.any { it.activity.isActive || it.activity.isQueued } || media.any { it.isActive } || isUploading || isHeld
    private val isUploading get() = uploads.any { it.problem == null }
  }

  fun build(context: Context, state: State): Notification {
    val words = Languages.wrap(context)
    val resources = words.resources
    val moving = state.moving
    val count = moving.items.size
    val progress = moving.progress.takeIf { moving.isDownloading }
    val title = when {
      state.waiting != null -> words.getString(state.waiting)
      count == 1 -> moving.items.single().name
      count > 0 -> listOfNotNull(resources.getQuantityString(R.plurals.transfer_count, count, count), progress?.let { Format.percent(it) }).joinToString(" · ")
      state.upload >= 1 -> resources.getQuantityString(R.plurals.uploading_count, state.torrents.count { it.activity == Activity.seeding }, state.torrents.count { it.activity == Activity.seeding })
      state.uploads.isNotEmpty() -> state.uploads.first().name
      else -> words.getString(R.string.working)
    }
    val speeds = listOfNotNull(
      words.getString(R.string.at_down, Format.rate(state.download)).takeIf { state.download >= 1 }, words.getString(R.string.at_up, Format.rate(state.upload)).takeIf { state.upload >= 1 },
      moving.eta?.let { words.getString(R.string.time_remaining, Format.eta(it)) }).joinToString("  ")
    val color = accent(context)
    val show = PendingIntent.getActivity(context, ID, Intent(context, MainActivity::class.java).setAction(Intent.ACTION_MAIN), PendingIntent.FLAG_IMMUTABLE)
    val builder = NotificationCompat.Builder(context, Channels.PROGRESS)
      .setSmallIcon(R.drawable.ic_notification).setColor(color).setContentTitle(title).setContentText(speeds.ifEmpty { null }).setContentIntent(show)
      .setOngoing(true).setOnlyAlertOnce(true).setShowWhen(false).setCategory(NotificationCompat.CATEGORY_PROGRESS).setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
      .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
    val isPaused = state.waiting != null
    if (!isPaused) builder.addAction(0, words.getString(if (count == 1) R.string.pause else R.string.pause_all), CommandReceiver.intent(context, Command.PauseAll, CommandReceiver.LIVE))
    else builder.addAction(0, words.getString(R.string.open), show)
    builder.addAction(0, words.getString(R.string.alternative_speeds), CommandReceiver.intent(context, Command.ToggleSlow))

    if (moving.isDownloading) builder.setLargeIcon(icon(progress))
    if (progress != null) {
      val value = (progress * 1000).toInt()
      builder.setProgress(1000, value, false)
      builder.setStyle(
        NotificationCompat.ProgressStyle().setStyledByProgress(true).setProgress(value).setProgressTrackerIcon(IconCompat.createWithBitmap(tracker(context)))
          .setProgressSegments(segments(context, color)))
      // What fits beside the camera.
      builder.setShortCriticalText(Format.percent(progress))
    } else if (moving.isDownloading) {
      builder.setProgress(0, 0, true).setStyle(NotificationCompat.ProgressStyle().setProgressIndeterminate(true))
      builder.setShortCriticalText(Format.compactRate(state.download))
    } else {
      builder.setShortCriticalText("↑" + Format.compactRate(state.upload))
    }
    // Only while something is on its way: seeding for days isn't news.
    builder.setRequestPromotedOngoing(moving.isDownloading && Swirl.get(context).settings.values.showLiveActivity)
    return builder.build()
  }

  /** Stays after everything was paused from the notification, so it can be resumed from there too. */
  fun paused(context: Context) {
    if (!NotificationManagerCompat.from(context).areNotificationsEnabled()) return
    val words = Languages.wrap(context)
    val count = Swirl.get(context).transfers.state.value.torrents.count { it.activity == Activity.paused && !it.isComplete }
    val notification = NotificationCompat.Builder(context, Channels.PROGRESS).setSmallIcon(R.drawable.ic_notification).setColor(context.getColor(R.color.swirl_blue))
      .setContentTitle(words.getString(R.string.paused)).setContentText(words.resources.getQuantityString(R.plurals.transfer_count, count, count)).setSilent(true).setAutoCancel(true)
      .setContentIntent(PendingIntent.getActivity(context, ID, Intent(context, MainActivity::class.java).setAction(Intent.ACTION_MAIN), PendingIntent.FLAG_IMMUTABLE))
      .addAction(0, words.getString(R.string.resume_all), CommandReceiver.intent(context, Command.ResumeAll, CommandReceiver.LIVE, PAUSED)).build()
    context.getSystemService(NotificationManager::class.java).notify(PAUSED, notification)
  }

  /** The wallpaper's colour with Material You. */
  private fun accent(context: Context) =
    context.getColor(if (Build.VERSION.SDK_INT >= 31 && Swirl.get(context).prefs.values.usesMaterialYou) android.R.color.system_accent1_600 else R.color.swirl_blue)

  /** The bar in the arrow's colours, or in the wallpaper's with Material You. Their lengths add up to 1000. */
  private fun segments(context: Context, color: Int): List<NotificationCompat.ProgressStyle.Segment> {
    if (Swirl.get(context).prefs.values.usesMaterialYou) return listOf(NotificationCompat.ProgressStyle.Segment(1000).setColor(color))
    val colors = ArrowArtwork.layers.map { it.top.toArgb() }
    return colors.mapIndexed { index, one -> NotificationCompat.ProgressStyle.Segment(1000 * (index + 1) / colors.size - 1000 * index / colors.size).setColor(one) }
  }

  private var lastIcon: Pair<Int, Bitmap>? = null

  /** Swirl's icon, which fills from bottom to top. It's drawn again only when that can be seen. */
  private fun icon(progress: Double?): Bitmap {
    val level = iconLevel(progress)
    lastIcon?.let { (last, bitmap) -> if (last == level) return bitmap }
    return fillingIcon(level / 50f, 192).asAndroidBitmap().also { lastIcon = level to it }
  }

  /** In steps of a fiftieth. What has begun always shows a little, and what isn't finished never looks full. */
  internal fun iconLevel(progress: Double?) = if (progress == null || progress <= 0) 0 else if (progress >= 1) 50 else (progress * 50).toInt().coerceIn(5, 47)

  private var trackerIcon: Bitmap? = null

  /** The arrow in its own colours, which slides along the bar. */
  private fun tracker(context: Context): Bitmap = trackerIcon ?: createBitmap(96, 96).also { bitmap ->
    // The app's arrow points down. Here it points the way the bar goes.
    val isMirrored = context.resources.configuration.layoutDirection == View.LAYOUT_DIRECTION_RTL
    val canvas = Canvas(bitmap).apply { rotate(if (isMirrored) 90f else -90f, 48f, 48f) }
    ContextCompat.getDrawable(context, R.drawable.ic_arrows)!!.apply { setBounds(0, 0, 96, 96) }.draw(canvas)
    trackerIcon = bitmap
  }
}
