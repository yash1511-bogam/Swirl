package app.bitrig.swirl.ui.transfers

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.WaitReason
import app.bitrig.swirl.engine.remote.RemoteRight
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.store.Swirl
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.add.takes
import app.bitrig.swirl.ui.parts.ActionIcon
import app.bitrig.swirl.ui.parts.OutlinedButton
import app.bitrig.swirl.ui.parts.greeting
import app.bitrig.swirl.ui.parts.hasLargeText
import app.bitrig.swirl.ui.parts.paper
import app.bitrig.swirl.ui.remote.shownRight
import app.bitrig.swirl.ui.theme.LocalStatusColors
import java.util.Calendar

/** Says hello, and what happened in the meantime. */
@Composable
fun Greeting(moving: Moving, finished: Int, modifier: Modifier = Modifier, forget: () -> Unit) {
  val style = MaterialTheme.typography.bodyMedium
  Row(modifier.fillMaxWidth().heightIn(min = 44.dp).padding(horizontal = 4.dp), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
    FillingAppIcon(if (finished > 0) 1.0 else moving.progress, 40.dp)
    Column(Modifier.weight(1f), Arrangement.spacedBy(2.dp)) {
      Text(stringResource(greeting(if (Swirl.demoIsForStores) 9 else Calendar.getInstance().get(Calendar.HOUR_OF_DAY))), style = MaterialTheme.typography.titleMedium)
      Text(news(moving, finished), color = MaterialTheme.colorScheme.onSurfaceVariant, style = style, maxLines = if (hasLargeText) 4 else 2, overflow = TextOverflow.Ellipsis)
    }
    if (finished > 0) ActionIcon(R.drawable.ic_close, stringResource(R.string.close), Modifier.takes(44.dp), color = MaterialTheme.colorScheme.onSurfaceVariant, act = forget)
  }
}

@Composable
private fun news(moving: Moving, finished: Int): String {
  val eta = moving.eta
  return when {
    finished > 0 -> pluralStringResource(R.plurals.news_finished, finished, finished)
    moving.isDownloading && eta != null -> stringResource(R.string.news_arrives, Format.eta(eta))
    moving.isDownloading -> stringResource(R.string.news_on_the_way)
    !moving.isEmpty -> stringResource(R.string.news_sharing)
    else -> stringResource(R.string.news_quiet)
  }
}

/**
 * Why transfers wait, when that's because of the phone or a time plan, in the engine's words, and a way to go on anyway where that's safe.
 * @param isHere It's about this phone's own transfers, also while a server is shown, as on the page of its network and battery: "Continue"
 * changes this phone's conditions then. Otherwise it's about what the screens show, whose conditions only a device that manages it changes.
 */
@Composable
fun WaitingNotice(app: AppModel, reason: WaitReason, modifier: Modifier = Modifier, isHere: Boolean = false) {
  val haptics = LocalHaptics.current
  val mayChange = isHere || shownRight(app) >= RemoteRight.manage
  val icon = when (reason.kind) {
    "lowBattery", "notCharging" -> R.drawable.ic_battery
    "timePlan", "queue" -> R.drawable.ic_schedule
    "heat", "inUse" -> R.drawable.ic_warning
    else -> R.drawable.ic_wifi
  }
  Row(modifier.fillMaxWidth().paper(RoundedCornerShape(20.dp)).padding(16.dp), Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
    Icon(painterResource(icon), null, Modifier.size(26.dp), LocalStatusColors.current.warning)
    Text(reason.message, Modifier.weight(1f), style = MaterialTheme.typography.bodyMedium)
    if (mayChange && app.swirl.queue.canAllowAnyway(reason)) OutlinedButton({
      haptics.select()
      if (isHere) app.swirl.queue.allowAnywayHere(reason) else app.swirl.queue.allowAnyway(reason)
    }) { Text(stringResource(R.string.continue_button), color = MaterialTheme.colorScheme.primary) }
  }
}
