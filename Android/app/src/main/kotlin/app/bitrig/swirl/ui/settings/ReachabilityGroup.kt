package app.bitrig.swirl.ui.settings

import android.text.format.DateUtils
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.ReachabilityLine
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.parts.ActionIcon
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.theme.LocalStatusColors
import app.bitrig.swirl.ui.theme.StatusColors

/**
 * "Can Others Reach Swirl?" on the Connection page: the answer, one line each for the port, the router, IPv4, IPv6, the DHT,
 * uTP and a proxy or VPN with why and what to do, and the check from outside where this build has a service for it.
 */
@Composable
fun ReachabilityGroup(app: AppModel) {
  val state by app.transfers.state.collectAsStateWithLifecycle()
  val status = LocalStatusColors.current
  val reachability = state.statistics.reachability
  val check = reachability.check
  // The check from outside asks about the device that's shown: on a server, with the right to manage it.
  val mayManage = mayChangeSettings(app)
  val canCheck = check.isAvailable
  val footer = listOfNotNull(
    stringResource(R.string.reachability_note),
    stringResource(R.string.reachability_check_note).takeIf { canCheck },
  ).joinToString("\n\n")
  Group(Modifier.readable(), stringResource(R.string.reachability_title), footer) {
    if (reachability.lines.isNotEmpty()) {
      row {
        Row(
          reachability.summary, Modifier.semantics(mergeDescendants = true) { stateDescription = reachability.verdictName },
          icon = icon(reachability.verdict), iconColor = color(reachability.verdict, status))
      }
      for (line in reachability.lines) row { LineRow(line, status) }
    }
    if (canCheck) {
      row {
        val detail = when {
          check.isRunning -> stringResource(R.string.checking_connection)
          check.unavailableReason != null -> check.unavailableReason
          check.problem != null -> check.problem
          else -> check.finishedAt?.let { stringResource(R.string.checked_ago, relative(it)) }
        }
        Row(stringResource(R.string.check_from_outside), detail = detail, isEnabled = check.canRun && mayManage) {
          ActionIcon(R.drawable.ic_search, stringResource(R.string.check_from_outside), isEnabled = check.canRun && mayManage) {
            app.swirl.stores.perform { call("reachability.check") }
          }
        }
      }
    }
  }
}

/** One line: the topic with its verdict, what it is now, why, and what to do. */
@Composable
private fun LineRow(line: ReachabilityLine, status: StatusColors) {
  Row(
    line.title, Modifier.semantics(mergeDescendants = true) { stateDescription = line.verdictName }, icon = icon(line.verdict),
    iconColor = color(line.verdict, status),
    below = {
      line.value?.let { Text(it, color = MaterialTheme.colorScheme.onSurface, style = MaterialTheme.typography.bodyMedium) }
      Text(line.reason, color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
      line.nextStep?.let { Text(it, color = MaterialTheme.colorScheme.onSurface, style = MaterialTheme.typography.bodyMedium) }
    })
}

private fun icon(verdict: String) = when (verdict) {
  "good" -> R.drawable.ic_check_circle
  "notWorking" -> R.drawable.ic_cancel
  else -> R.drawable.ic_warning
}

private fun color(verdict: String, status: StatusColors): Color = when (verdict) {
  "good" -> status.upload
  "notWorking" -> status.error
  else -> status.warning
}

/** "2 minutes ago", in the person's language. */
private fun relative(seconds: Double): String =
  DateUtils.getRelativeTimeSpanString((seconds * 1000).toLong(), System.currentTimeMillis(), DateUtils.MINUTE_IN_MILLIS).toString()
