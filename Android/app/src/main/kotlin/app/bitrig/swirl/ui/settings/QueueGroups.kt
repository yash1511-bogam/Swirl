package app.bitrig.swirl.ui.settings

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.SeedingOrder
import app.bitrig.swirl.engine.WaitReason
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.feeds.durationWords
import app.bitrig.swirl.ui.feeds.withValue
import app.bitrig.swirl.ui.parts.ChoiceRow
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.LinkRow
import app.bitrig.swirl.ui.parts.OutlinedButton
import app.bitrig.swirl.ui.parts.StepperRow
import app.bitrig.swirl.ui.parts.SwitchRow
import app.bitrig.swirl.ui.parts.TextButton
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.theme.LocalStatusColors

// The queue's own rules on the Queue page: slow transfers that make room, the order of seeds, and the history of what moved.

private val patienceChoices = listOf(60, 120, 5 * 60, 10 * 60, 30 * 60, 3_600)

/** A page of the queue that opens over the settings, or beside them: "queue/plan/<id>", "queue/wifi", "queue/serverWifi" or "queue/statistics". */
@Composable
fun QueuePage(app: AppModel, page: String, back: () -> Unit) {
  when (page.substringBefore('/')) {
    "plan" -> TimePlanEditor(app, page.substringAfter('/', "new"), back)
    "wifi" -> WifiNetworksPage(app, back)
    "serverWifi" -> ServerWifiPage(app, back)
    "statistics" -> StatisticsPage(app, back)
  }
}

/** What the Queue page has beyond the numbers of transfers at the same time: the server's while one is shown. */
fun LazyListScope.queueRuleItems(app: AppModel) {
  item("slow") { ServerSettings(app) { SlowGroup(app) } }
  item("seeding order") { ServerSettings(app) { SeedingOrderGroup(app) } }
  item("statistics") {
    Group(Modifier.readable()) {
      row { LinkRow(stringResource(R.string.statistics), stringResource(R.string.q_statistics_detail), R.drawable.ic_chart) { app.open("queue/statistics") } }
    }
  }
}

@Composable
private fun SlowGroup(app: AppModel) {
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val slow = settings.queue.slow
  val queue = app.swirl.queue
  Group(Modifier.readable(), stringResource(R.string.q_slow_title), stringResource(R.string.q_slow_note)) {
    row { SwitchRow(stringResource(R.string.q_slow_switch), slow.isEnabled, icon = R.drawable.ic_turtle) { on -> queue.change { copy(slow = this.slow.copy(isEnabled = on)) } } }
    if (slow.isEnabled) {
      row {
        StepperRow(stringResource(R.string.q_slow_download), (slow.downloadThreshold / 1024).coerceIn(1, 100_000), 1..100_000, unit = stringResource(R.string.kbps_unit)) {
          queue.change { copy(slow = this.slow.copy(downloadThreshold = it * 1024)) }
        }
      }
      row {
        StepperRow(stringResource(R.string.q_slow_upload), (slow.uploadThreshold / 1024).coerceIn(1, 100_000), 1..100_000, unit = stringResource(R.string.kbps_unit)) {
          queue.change { copy(slow = this.slow.copy(uploadThreshold = it * 1024)) }
        }
      }
      row {
        ChoiceRow(stringResource(R.string.q_slow_patience), withValue(patienceChoices, slow.patience), slow.patience, { durationWords(it.toDouble()) }, icon = R.drawable.ic_timer) {
          queue.change { copy(slow = this.slow.copy(patience = it)) }
        }
      }
    }
  }
}

@Composable
private fun SeedingOrderGroup(app: AppModel) {
  val settings by app.settings.state.collectAsStateWithLifecycle()
  val order = settings.queue.seedingOrder
  Group(Modifier.readable(), stringResource(R.string.q_seeding_order), stringResource(if (order == SeedingOrder.need) R.string.q_order_need_note else R.string.q_order_queue_note)) {
    row {
      ChoiceRow(stringResource(R.string.q_seeding_order), SeedingOrder.entries, order, { stringResource(if (it == SeedingOrder.need) R.string.q_order_need else R.string.q_order_queue) }, icon = R.drawable.ic_sort) {
        app.swirl.queue.change { copy(seedingOrder = it) }
      }
    }
  }
}

// Why a transfer waits

/** The page whose setting a reason comes from: on a server, its conditions are on its Queue page. */
private fun WaitReason.page(isServer: Boolean): String = when (kind) {
  "queue" -> "settings/queue"
  "timePlan" -> "settings/bandwidth"
  "otherNetwork", "avoidedNetwork", "networkNameUnknown" -> if (isServer) "queue/serverWifi" else "queue/wifi"
  else -> if (isServer) "settings/queue" else "settings/battery"
}

private fun WaitReason.icon(): Int = when (kind) {
  "queue" -> R.drawable.ic_queue
  "timePlan" -> R.drawable.ic_schedule
  "lowBattery", "notCharging" -> R.drawable.ic_battery
  "heat", "inUse" -> R.drawable.ic_warning
  "mobileData", "dataLimit", "roaming" -> R.drawable.ic_phone
  else -> R.drawable.ic_wifi
}

/**
 * Why a transfer waits, in the engine's words, with a way to go on anyway where that's safe, and the setting it comes from. On the
 * transfer's page, in both looks.
 */
@Composable
fun WaitingCard(app: AppModel, reason: WaitReason, modifier: Modifier = Modifier) {
  val haptics = LocalHaptics.current
  val queue = app.swirl.queue
  // On a server, these lead to its own conditions and time plans, which only a device that manages it changes.
  val chosen by app.swirl.remote.chosen.collectAsStateWithLifecycle()
  val mayChange = mayChangeSettings(app)
  Group(modifier.readable(), stringResource(R.string.wait_title)) {
    row {
      Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 12.dp), Arrangement.spacedBy(10.dp)) {
        androidx.compose.foundation.layout.Row(horizontalArrangement = Arrangement.spacedBy(12.dp), verticalAlignment = Alignment.Top) {
          Icon(painterResource(reason.icon()), null, Modifier.size(24.dp), LocalStatusColors.current.warning)
          // The engine's words say until when, where it knows.
          Text(reason.message, Modifier.weight(1f), style = MaterialTheme.typography.bodyLarge)
        }
        androidx.compose.foundation.layout.Row(Modifier.fillMaxWidth(), Arrangement.spacedBy(8.dp, Alignment.End), Alignment.CenterVertically) {
          TextButton({ app.open(reason.page(chosen != null)) }) { Text(stringResource(R.string.wait_settings)) }
          if (mayChange && queue.canAllowAnyway(reason)) OutlinedButton({
            haptics.select()
            queue.allowAnyway(reason)
          }) { Text(stringResource(R.string.continue_button), color = MaterialTheme.colorScheme.primary) }
        }
      }
    }
  }
}
