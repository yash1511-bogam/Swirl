package app.bitrig.swirl.ui.settings

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.Button
import androidx.compose.material3.Icon
import androidx.compose.material3.LoadingIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleResumeEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.system.Change
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.system.Update
import app.bitrig.swirl.system.UpdateStep
import app.bitrig.swirl.system.Updates
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.parts.ActionIcon
import app.bitrig.swirl.ui.parts.Bar
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.theme.LocalStatusColors

/** A newer version, from being found to being installed. */
@Composable
fun UpdateRow(app: AppModel, update: Update) {
  val context = LocalContext.current
  val step = update.step
  // It's allowed outside of Swirl, so it may have changed on the way back.
  var mayInstall by remember { mutableStateOf(true) }
  LifecycleResumeEffect(Unit) {
    mayInstall = Updates.mayInstall(context)
    onPauseOrDispose {}
  }
  val title = when (step) {
    UpdateStep.Found -> R.string.update_available
    is UpdateStep.Loading -> R.string.update_loading
    UpdateStep.Checking -> R.string.update_checking
    UpdateStep.Ready -> R.string.update_ready
    is UpdateStep.Failed -> R.string.update_failed
  }
  val version = stringResource(R.string.version_name, update.release.version)
  val detail = when (step) {
    UpdateStep.Ready -> version + "\n" + stringResource(if (mayInstall) R.string.update_install_detail else R.string.update_allow)
    is UpdateStep.Failed -> step.reason?.let { stringResource(it) } ?: step.message.ifBlank { version }
    else -> version
  }
  Row(
    stringResource(title), detail = detail, icon = if (step is UpdateStep.Failed) R.drawable.ic_error else R.drawable.ic_update,
    iconColor = if (step is UpdateStep.Failed) MaterialTheme.colorScheme.error else LocalStatusColors.current.upload,
    below = if (step is UpdateStep.Loading) { { Loaded(step) } } else null,
  ) {
    when (step) {
      UpdateStep.Found -> Button({ Updates.load(context, app.swirl.scope) }) { Text(stringResource(R.string.update_dots)) }
      is UpdateStep.Loading -> ActionIcon(R.drawable.ic_close, stringResource(R.string.update_stop)) { Updates.stop() }
      UpdateStep.Checking -> LoadingIndicator()
      UpdateStep.Ready -> Button({ Updates.install(context) }) { Text(stringResource(R.string.install)) }
      is UpdateStep.Failed -> Button({ Updates.load(context, app.swirl.scope) }) { Text(stringResource(R.string.try_again)) }
    }
  }
}

/** What the newer versions bring, once somebody opens it. It's a part of the list, so everything below makes room for it. */
@Composable
fun WhatsNewRow(update: Update) {
  val releases = update.newer.filter { it.changes.isNotEmpty() }
  var isOpen by rememberSaveable { mutableStateOf(false) }
  val turn by animateFloatAsState(if (isOpen) 180f else 0f, label = "turn")
  val quiet = MaterialTheme.colorScheme.onSurfaceVariant
  Column {
    val state = stringResource(if (isOpen) R.string.expanded else R.string.collapsed)
    Row(stringResource(R.string.whats_new), Modifier.semantics { stateDescription = state }.clickable(role = Role.Button) { isOpen = !isOpen }) {
      Icon(painterResource(R.drawable.ic_expand_more), null, Modifier.size(24.dp).rotate(turn), quiet)
    }
    AnimatedVisibility(isOpen, enter = expandVertically() + fadeIn(), exit = shrinkVertically() + fadeOut()) {
      Column(Modifier.fillMaxWidth().padding(horizontal = 20.dp).padding(bottom = 16.dp), Arrangement.spacedBy(10.dp)) {
        releases.forEachIndexed { index, release ->
          // With just one, its version is right above.
          if (releases.size > 1) Text(
            stringResource(R.string.version_name, release.version), Modifier.padding(top = if (index > 0) 10.dp else 0.dp), color = quiet, style = MaterialTheme.typography.labelMedium)
          release.changes.forEach { change ->
            when (change.kind) {
              Change.Kind.Title -> Text(bold(change.text), style = MaterialTheme.typography.titleSmall)
              Change.Kind.Text -> Text(bold(change.text), style = MaterialTheme.typography.bodyMedium)
              Change.Kind.Point -> Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Text("•", Modifier.clearAndSetSemantics {}, color = quiet, style = MaterialTheme.typography.bodyMedium)
                Text(bold(change.text), style = MaterialTheme.typography.bodyMedium)
              }
            }
          }
        }
      }
    }
  }
}

/** Shows **these** words in bold. */
private fun bold(text: String) = buildAnnotatedString {
  text.split("**").forEachIndexed { index, part -> if (index % 2 == 1) withStyle(SpanStyle(fontWeight = FontWeight.SemiBold)) { append(part) } else append(part) }
}

@Composable
private fun Loaded(step: UpdateStep.Loading) {
  val part = if (step.total > 0) step.received.toDouble() / step.total else 0.0
  Bar(part, MaterialTheme.colorScheme.primary, Modifier.padding(top = 12.dp, bottom = 6.dp), isMoving = true)
  val quiet = MaterialTheme.colorScheme.onSurfaceVariant
  Row(Modifier.fillMaxWidth(), Arrangement.SpaceBetween) {
    Text(stringResource(R.string.of_amount, Format.bytes(step.received), Format.bytes(step.total)), color = quiet, style = MaterialTheme.typography.bodySmall)
    Text(Format.percent(part), color = quiet, style = MaterialTheme.typography.bodySmall)
  }
}

/** Lets Android ask about a new version that has just arrived, wherever one is in the app by then. Not over a film: that has a window of its own. */
@Composable
fun UpdateAsker() {
  val context = LocalContext.current
  val asks by Updates.asks.collectAsStateWithLifecycle(minActiveState = Lifecycle.State.RESUMED)
  LaunchedEffect(asks) { if (asks) Updates.install(context) }
}
