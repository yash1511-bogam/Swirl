package app.bitrig.swirl.ui.parts

import android.content.res.Resources
import androidx.annotation.DrawableRes
import androidx.annotation.StringRes
import androidx.compose.runtime.Composable
import androidx.compose.ui.graphics.Color
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.Activity
import app.bitrig.swirl.engine.AudioFormat
import app.bitrig.swirl.engine.CloudField
import app.bitrig.swirl.engine.CloudProvider
import app.bitrig.swirl.engine.FilePriority
import app.bitrig.swirl.engine.MediaInfo
import app.bitrig.swirl.engine.MediaItem
import app.bitrig.swirl.engine.MediaKind
import app.bitrig.swirl.engine.MediaOptions
import app.bitrig.swirl.engine.Torrent
import app.bitrig.swirl.engine.TransferPriority
import app.bitrig.swirl.engine.VideoFormat
import app.bitrig.swirl.store.SwipeAction
import app.bitrig.swirl.store.Tab
import app.bitrig.swirl.store.problem
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.ui.theme.LocalStatusColors
import app.bitrig.swirl.ui.transfers.cloudSeedingStatus

// Names, icons and colours for the engine's values: one place for all of them, as on the Mac.

val Activity.title: Int
  @StringRes get() = when (this) {
    Activity.checking -> R.string.checking
    Activity.fetchingMetadata -> R.string.fetching_metadata
    Activity.downloading -> R.string.downloading
    Activity.seeding -> R.string.seeding
    Activity.paused -> R.string.paused
    Activity.stopped -> R.string.stopped
    Activity.queuedForDownload -> R.string.queued
    Activity.queuedForSeeding -> R.string.queued_to_seed
    Activity.error -> R.string.error
  }

val Activity.icon: Int
  @DrawableRes get() = when (this) {
    Activity.checking -> R.drawable.ic_sync
    Activity.fetchingMetadata -> R.drawable.ic_search
    Activity.downloading -> R.drawable.ic_arrow_circle_down
    Activity.seeding -> R.drawable.ic_arrow_circle_up
    Activity.paused, Activity.stopped -> R.drawable.ic_pause_circle
    Activity.queuedForDownload, Activity.queuedForSeeding -> R.drawable.ic_schedule
    Activity.error -> R.drawable.ic_warning
  }

val Activity.color: Color
  @Composable get() = when (this) {
    Activity.downloading, Activity.fetchingMetadata -> LocalStatusColors.current.download
    Activity.seeding -> LocalStatusColors.current.upload
    Activity.checking -> LocalStatusColors.current.checking
    Activity.error -> LocalStatusColors.current.error
    else -> LocalStatusColors.current.resting
  }

/** One line with the most useful number for what it's doing. */
fun Torrent.status(resources: Resources): String = when {
  // A regular check goes on while it seeds, also while it's paused or stopped.
  check != null && (activity == Activity.checking || activity == Activity.seeding || activity == Activity.paused || activity == Activity.stopped || activity == Activity.queuedForSeeding) ->
    check.words(resources, activity)
  activity == Activity.checking -> resources.getString(R.string.checking_percent, Format.percent(checkProgress ?: 0.0))
  (activity == Activity.downloading || activity == Activity.queuedForDownload || activity == Activity.queuedForSeeding) && notice != null -> resources.getString(R.string.waiting_reason, notice)
  activity == Activity.downloading && destination != null && progress >= 0.999 -> resources.getString(R.string.finishing_upload)
  activity == Activity.downloading && isStalled -> resources.getString(R.string.stalled)
  activity == Activity.stopped && isComplete && destination != null -> resources.getString(R.string.saved_to_cloud)
  activity == Activity.downloading && eta != null -> resources.getString(R.string.time_remaining, Format.eta(eta))
  activity == Activity.seeding && cloudSeeding?.isOn == true -> cloudSeedingStatus(resources)
  activity == Activity.seeding -> resources.getQuantityString(R.plurals.seeding_to_peers, connectedPeers, connectedPeers)
  activity == Activity.error && errorMessage != null -> errorMessage
  else -> resources.getString(activity.title)
}

val TransferPriority.title: Int
  @StringRes get() = when (this) {
    TransferPriority.highest -> R.string.highest
    TransferPriority.high -> R.string.high
    TransferPriority.normal -> R.string.medium
    TransferPriority.low -> R.string.low
  }

val TransferPriority.icon: Int
  @DrawableRes get() = when (this) {
    TransferPriority.highest -> R.drawable.ic_double_up
    TransferPriority.high -> R.drawable.ic_up
    TransferPriority.normal -> R.drawable.ic_remove
    TransferPriority.low -> R.drawable.ic_down
  }

val FilePriority.title: Int
  @StringRes get() = when (this) {
    FilePriority.highest -> R.string.highest
    FilePriority.high -> R.string.high
    FilePriority.normal -> R.string.medium
    FilePriority.low -> R.string.low
    FilePriority.skip -> R.string.dont_download
  }

/** For under an icon, where there's only room for a short word. */
val Tab.shortTitle: Int
  @StringRes get() = when (this) {
    Tab.transfers -> R.string.tab_transfers
    Tab.media -> R.string.downloads
    Tab.settings -> R.string.tab_settings
    else -> title
  }

val Tab.title: Int
  @StringRes get() = when (this) {
    Tab.transfers -> R.string.transfers
    Tab.media -> R.string.downloads
    Tab.cloud -> R.string.cloud
    Tab.feeds -> R.string.feeds
    Tab.settings -> R.string.settings
  }

val Tab.icon: Int
  @DrawableRes get() = when (this) {
    Tab.transfers -> R.drawable.ic_swap
    Tab.media -> R.drawable.ic_download
    Tab.cloud -> R.drawable.ic_cloud
    Tab.feeds -> R.drawable.ic_rss
    Tab.settings -> R.drawable.ic_settings
  }

val SwipeAction.title: Int
  @StringRes get() = when (this) {
    SwipeAction.pauseOrResume -> R.string.pause_or_resume
    SwipeAction.remove -> R.string.remove
    SwipeAction.priority -> R.string.highest_priority
    SwipeAction.select -> R.string.select
    SwipeAction.share -> R.string.share_magnet
    SwipeAction.none -> R.string.nothing
  }

val SwipeAction.icon: Int
  @DrawableRes get() = when (this) {
    SwipeAction.pauseOrResume -> R.drawable.ic_pause
    SwipeAction.remove -> R.drawable.ic_delete
    SwipeAction.priority -> R.drawable.ic_double_up
    SwipeAction.select -> R.drawable.ic_check_circle
    SwipeAction.share -> R.drawable.ic_share
    SwipeAction.none -> R.drawable.ic_close
  }

// Video and audio

fun VideoFormat.name(resources: Resources) = title ?: resources.getString(R.string.original)
fun AudioFormat.name(resources: Resources) = title ?: resources.getString(R.string.original)

/** "MP4 · 1080p" or "MP3 · 320 kbps". */
fun MediaOptions.summary(resources: Resources): String = when (kind) {
  MediaKind.video -> listOfNotNull(videoFormat.name(resources), maxHeight?.let { "${it}p" })
  MediaKind.audio -> listOfNotNull(audioFormat.name(resources), audioBitrate?.takeIf { audioFormat.hasBitrate }?.let { resources.getString(R.string.kbps, it) })
}.joinToString(" · ")

/** "Someone · 12 items · 10:35". */
fun MediaInfo.detail(resources: Resources): String = listOfNotNull(
  author, entries.size.takeIf { it > 0 }?.let { resources.getQuantityString(R.plurals.items_count, it, it) }, duration?.let(Format::duration)).joinToString(" · ")

/** How it's going, in fewer and fewer words for less and less room: what's left out first matters least. */
fun MediaItem.details(resources: Resources): List<String> {
  val part = fraction?.let { Format.percent(it) }
  val summary = options.summary(resources)
  return when (state) {
    MediaItem.State.waiting -> shorter(listOf(resources.getString(R.string.waiting), summary), listOf(1))
    MediaItem.State.converting -> shorter(listOf(resources.getString(R.string.converting), summary), listOf(1))
    MediaItem.State.paused -> shorter(listOf(resources.getString(R.string.paused), part, summary), listOf(2, 1))
    MediaItem.State.failed -> listOf(problem() ?: resources.getString(R.string.error))
    MediaItem.State.finished -> shorter(listOf(author, duration?.let(Format::duration), summary, totalBytes?.let(Format::bytes)), listOf(2, 0, 3))
    MediaItem.State.downloading -> {
      if (receivedBytes <= 0) return listOf(resources.getString(R.string.preparing))
      val amount = totalBytes?.let { resources.getString(R.string.of_amount, Format.bytes(receivedBytes), Format.bytes(it)) } ?: Format.bytes(receivedBytes)
      val rate = if (bytesPerSecond >= 1) Format.rate(bytesPerSecond) else null
      val time = eta?.takeIf { it >= 1 }?.let { Format.eta(it) }
      val long = shorter(listOf(part, amount, rate, time?.let { resources.getString(R.string.time_remaining, it) }), listOf(1))
      // The word "remaining" goes before the time does.
      long + shorter(listOf(part, rate, time), listOf(2, 1))
    }
  }.filter { it.isNotEmpty() }.distinct().ifEmpty { listOf(summary) }
}

/** The parts in one line, and then without one more of them each time, in this order. */
internal fun shorter(parts: List<String?>, leaves: List<Int>): List<String> =
  (0..leaves.size).map { count -> parts.filterIndexed { index, _ -> index !in leaves.take(count) }.filterNotNull().joinToString(" · ") }

// Files

private val films = setOf("mp4", "mkv", "avi", "mov", "webm", "m4v", "ts", "m2ts", "flv", "wmv", "mpg", "mpeg", "3gp", "ogv")
private val sounds = setOf("mp3", "m4a", "flac", "wav", "ogg", "opus", "aac", "alac", "wma", "aiff", "m4b")
private val archives = setOf("zip", "rar", "7z", "gz", "xz", "tar", "bz2", "zst", "iso", "dmg", "img", "apk")

fun extension(name: String) = name.substringAfterLast('.', "").lowercase()
fun isPlayable(name: String) = extension(name).let { it in films || it in sounds }
fun isAudio(name: String) = extension(name) in sounds

@DrawableRes
fun fileIcon(name: String): Int {
  val kind = extension(name)
  val type = Folders.type(name)
  return when {
    kind in films || type.startsWith("video/") -> R.drawable.ic_movie
    kind in sounds || type.startsWith("audio/") -> R.drawable.ic_music
    type.startsWith("image/") -> R.drawable.ic_image
    kind in archives -> R.drawable.ic_archive
    type.startsWith("text/") || kind == "pdf" -> R.drawable.ic_text_file
    else -> R.drawable.ic_file
  }
}

// Cloud

val CloudProvider.logo: Int
  @DrawableRes get() = when (this) {
    CloudProvider.backblaze -> R.drawable.cloud_backblaze
    CloudProvider.r2 -> R.drawable.cloud_r2
    CloudProvider.s3 -> R.drawable.cloud_s3
    CloudProvider.azure -> R.drawable.cloud_azure
    CloudProvider.gcs -> R.drawable.cloud_gcs
    CloudProvider.sftp, CloudProvider.ftp, CloudProvider.webdav, CloudProvider.smb -> R.drawable.ic_storage
    CloudProvider.retired -> R.drawable.ic_cloud_off
  }

/** What to do at the service to get what's asked for. */
val CloudProvider.explanation: Int
  @StringRes get() = when (this) {
    CloudProvider.backblaze -> R.string.guide_backblaze
    CloudProvider.r2 -> R.string.guide_r2
    CloudProvider.s3 -> R.string.guide_s3
    CloudProvider.azure -> R.string.guide_azure
    CloudProvider.gcs -> R.string.guide_gcs
    CloudProvider.sftp -> R.string.guide_sftp
    CloudProvider.ftp -> R.string.guide_ftp
    CloudProvider.webdav -> R.string.guide_webdav
    CloudProvider.smb -> R.string.guide_smb
    // Never shown: a retired connection has no form. It can only be removed.
    CloudProvider.retired -> R.string.remove_connection_detail
  }

@StringRes
fun CloudProvider.title(field: CloudField): Int = when (field) {
  CloudField.keyID -> when (this) {
    CloudProvider.backblaze -> R.string.field_key_id
    CloudProvider.gcs -> R.string.field_access_key
    else -> R.string.field_access_key_id
  }
  CloudField.secretKey -> when (this) {
    CloudProvider.backblaze -> R.string.field_application_key
    CloudProvider.azure -> R.string.field_access_key
    CloudProvider.gcs -> R.string.field_secret
    else -> R.string.field_secret_access_key
  }
  CloudField.accountID -> R.string.field_account_id
  CloudField.accountName -> R.string.field_account_name
  CloudField.region -> R.string.field_region
  CloudField.bucket -> if (this == CloudProvider.azure) R.string.field_container else R.string.field_bucket
  CloudField.host -> R.string.field_host
  CloudField.port -> R.string.field_port
  CloudField.security -> R.string.field_security
  CloudField.username -> R.string.field_username
  CloudField.password -> R.string.field_password
  CloudField.privateKey -> R.string.field_private_key
  CloudField.share -> R.string.field_share
  CloudField.folder -> R.string.field_folder
  CloudField.domain -> R.string.field_domain
}

/** An example for an empty field, the same in every language. */
fun CloudProvider.example(field: CloudField): String = when (field) {
  CloudField.region -> "us-east-1"
  CloudField.bucket -> "my-files"
  CloudField.host -> if (this == CloudProvider.webdav) "https://cloud.example.com" else if (this == CloudProvider.smb) "nas.local" else "$name.example.com"
  CloudField.port -> if (this == CloudProvider.sftp) "22" else if (this == CloudProvider.smb) "445" else "21"
  CloudField.share -> "Media"
  else -> ""
}

/** "Good evening", or whatever fits the time. */
@StringRes
fun greeting(hour: Int): Int = when (hour) {
  in 5..11 -> R.string.good_morning
  in 12..17 -> R.string.good_afternoon
  in 18..22 -> R.string.good_evening
  else -> R.string.good_night
}

