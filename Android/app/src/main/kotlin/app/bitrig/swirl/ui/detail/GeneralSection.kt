package app.bitrig.swirl.ui.detail

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Icon
import app.bitrig.swirl.ui.parts.IconButton
import androidx.compose.material3.MaterialTheme
import app.bitrig.swirl.ui.parts.Slider
import androidx.compose.material3.SliderState
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.Details
import app.bitrig.swirl.engine.Torrent
import app.bitrig.swirl.engine.TransferPriority
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.SheetContent
import app.bitrig.swirl.ui.add.Note
import app.bitrig.swirl.ui.categories.AfterwardsGroup
import app.bitrig.swirl.ui.categories.CategoryLinkRow
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.InfoRow
import app.bitrig.swirl.ui.parts.LinkRow
import app.bitrig.swirl.ui.parts.LocalMayChange
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.parts.StepperRow
import app.bitrig.swirl.ui.parts.SwitchRow
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.settings.WaitingCard
import app.bitrig.swirl.ui.transfers.PriorityPicker
import app.bitrig.swirl.ui.transfers.SendingLine
import app.bitrig.swirl.ui.transfers.cloudSeedingDetails
import kotlin.math.roundToInt

@Composable
fun GeneralSection(app: AppModel, torrent: Torrent, details: Details) {
  val context = LocalContext.current
  val ids = setOf(torrent.id)
  val store = app.transfers
  val rights = transferRights(app)
  val lookOnly = lookOnlyWords(app, rights)
  SectionList {
    lookOnly?.let { words -> item("look only") { Note(words, Modifier.readable()) } }
    torrent.waitReason?.let { reason -> item("why it waits") { WaitingCard(app, reason) } }
    item {
      Column(Modifier.readable(), Arrangement.spacedBy(12.dp)) {
        Text(stringResource(R.string.priority), Modifier.padding(start = 16.dp), MaterialTheme.colorScheme.primary, style = MaterialTheme.typography.titleSmall)
        PriorityPicker(TransferPriority.of(torrent.priority)) { store.setPriority(ids, it) }
      }
    }
    item {
      Group(Modifier.readable(), stringResource(R.string.transfer)) {
        row { InfoRow(stringResource(R.string.size), if (torrent.hasMetadata) Format.bytes(torrent.wantedSize) else stringResource(R.string.unknown)) }
        if (torrent.hasMetadata && torrent.totalSize != torrent.wantedSize) row { InfoRow(stringResource(R.string.total_size), Format.bytes(torrent.totalSize)) }
        if (!torrent.isComplete) row { InfoRow(stringResource(R.string.remaining), Format.eta(torrent.eta)) }
        row { InfoRow(stringResource(R.string.downloaded), Format.bytes(torrent.downloadedTotal)) }
        row { InfoRow(stringResource(R.string.uploaded), Format.bytes(torrent.uploadedTotal)) }
        row { InfoRow(stringResource(R.string.availability), Format.ratio(torrent.availability)) }
        // The upload half of a transfer to the cloud.
        torrent.sending?.let { sending ->
          row {
            Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 12.dp), Arrangement.spacedBy(8.dp)) {
              Text(stringResource(R.string.upload_to_cloud), Modifier.clearAndSetSemantics {}, style = MaterialTheme.typography.bodyLarge)
              SendingLine(sending)
            }
          }
        }
        if (details.wastedBytes > 0) row { InfoRow(stringResource(R.string.wasted), pluralStringResource(R.plurals.wasted_detail, details.hashFailures, Format.bytes(details.wastedBytes), details.hashFailures)) }
      }
    }
    if (torrent.afterwards != null) item { AfterwardsGroup(app, torrent) }
    item {
      Group(Modifier.readable(), stringResource(R.string.location)) {
        row {
          val cloud = torrent.cloud
          val place = if (cloud != null) (app.swirl.cloud.account(cloud.account)?.name ?: stringResource(R.string.removed_connection)) + (if (cloud.path.isEmpty()) "" else " › " + cloud.path.replace("/", " › "))
          else Folders.title(context, torrent.savePath)
          LinkRow(stringResource(R.string.save_to), place, if (cloud != null) R.drawable.ic_cloud else R.drawable.ic_folder) { app.reveal(torrent.id) }
        }
        row { InfoRow(stringResource(R.string.sort_added), Format.moment(torrent.addedDate)) }
        torrent.completedDate?.let { row { InfoRow(stringResource(R.string.completed), Format.moment(it)) } }
      }
    }
    item {
      Group(Modifier.readable(), stringResource(R.string.options)) {
        row { SwitchRow(stringResource(R.string.sequential), torrent.isSequential) { store.setSequential(ids, it) } }
        row {
          LinkRow(stringResource(R.string.labels), torrent.labels.joinToString(", ").ifEmpty { null }, isEnabled = rights.controls) { app.sheet = SheetContent.Labels(ids) }
        }
        row { CategoryLinkRow(app, torrent) }
        val down = torrent.downloadLimit
        val up = torrent.uploadLimit
        val unit = app.getString(R.string.kbps_unit)
        row { SwitchRow(stringResource(R.string.limit_download), down != null) { store.setLimits(torrent.id, if (it) 1_000 * 1024 else null, up) } }
        if (down != null) row { StepperRow(stringResource(R.string.download_limit), down / 1024, 1..1_000_000, 100, unit) { store.setLimits(torrent.id, it * 1024, up) } }
        row { SwitchRow(stringResource(R.string.limit_upload), up != null) { store.setLimits(torrent.id, down, if (it) 100 * 1024 else null) } }
        if (up != null) row { StepperRow(stringResource(R.string.upload_limit), up / 1024, 1..1_000_000, 50, unit) { store.setLimits(torrent.id, down, it * 1024) } }
      }
    }
    item {
      Group(Modifier.readable(), stringResource(R.string.seeding_goals)) {
        val ratio = torrent.ratioLimit
        val minutes = torrent.seedTimeLimitMinutes
        row { SwitchRow(stringResource(R.string.stop_at_ratio), ratio != null) { store.setSeedingGoals(torrent.id, if (it) 2.0 else null, minutes) } }
        if (ratio != null) row { RatioRow(ratio) { store.setSeedingGoals(torrent.id, it, minutes) } }
        row { SwitchRow(stringResource(R.string.stop_after_time), minutes != null) { store.setSeedingGoals(torrent.id, ratio, if (it) 24 * 60 else null) } }
        if (minutes != null) row {
          StepperRow(stringResource(R.string.seeding_time), minutes / 60, 1..720, detail = pluralStringResource(R.plurals.hours_count, minutes / 60, minutes / 60)) { store.setSeedingGoals(torrent.id, ratio, it * 60) }
        }
      }
    }
    item {
      Group(Modifier.readable(), stringResource(R.string.identity)) {
        torrent.infoHashV1?.let { row { HashRow(stringResource(R.string.hash_v1), it, app) } }
        torrent.infoHashV2?.let { row { HashRow(stringResource(R.string.hash_v2), it, app) } }
        torrent.version?.let { row { InfoRow(stringResource(R.string.format), if (it == "hybrid") stringResource(R.string.format_hybrid) else it.uppercase()) } }
        val pieces = details.pieces
        val length = details.pieceLength
        if (pieces != null && length != null) row { InfoRow(stringResource(R.string.pieces), "${Format.number(pieces.pieceCount)} × ${Format.bytes(length)}") }
        row { InfoRow(stringResource(R.string.privacy), stringResource(if (torrent.isPrivate) R.string.private_word else R.string.public_word)) }
        // What it shares, from this device and from the cloud.
        torrent.cloudSeeding?.let { seeding -> row { InfoRow(stringResource(R.string.shared_with_others), cloudSeedingDetails(seeding)) } }
        details.comment?.takeIf { it.isNotEmpty() }?.let { row { Row(stringResource(R.string.comment), detail = it) } }
        details.createdBy?.let { row { InfoRow(stringResource(R.string.created_by), it) } }
        details.creationDate?.let { row { InfoRow(stringResource(R.string.created), Format.day(it)) } }
      }
    }
  }
}

/** A ratio between 0.1 and 10, which clicks at every tenth. */
@Composable
fun RatioRow(ratio: Double, change: (Double) -> Unit) {
  val haptics = LocalHaptics.current
  var shown by remember(ratio) { mutableFloatStateOf(ratio.toFloat()) }
  val name = stringResource(R.string.ratio)
  Row(name, isEnabled = LocalMayChange.current, below = {
    val state = remember { SliderState(ratio.toFloat(), 0, 0.1f..10f) }
    LaunchedEffect(shown) { state.value = shown }
    Slider(
      state,
      {
        val next = (it * 10).roundToInt() / 10f
        if (next != shown) haptics.step()
        shown = next
      },
      Modifier.semantics { contentDescription = name }, onValueChangeFinished = { change(shown.toDouble()) })
  }) { Text(Format.ratio(shown.toDouble()), style = MaterialTheme.typography.titleMedium) }
}

@Composable
private fun HashRow(title: String, value: String, app: AppModel) {
  Row(
    title, Modifier.clickable(role = Role.Button) { app.copy(value) },
    below = { Text(value, color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodySmall, fontFamily = FontFamily.Monospace) },
  ) { IconButton({ app.copy(value) }) { Icon(painterResource(R.drawable.ic_copy), stringResource(R.string.copy)) } }
}
