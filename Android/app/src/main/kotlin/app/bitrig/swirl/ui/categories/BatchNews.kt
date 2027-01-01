package app.bitrig.swirl.ui.categories

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Snackbar
import androidx.compose.material3.SnackbarDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.feel.LocalReduceMotion
import app.bitrig.swirl.feel.Pushable
import app.bitrig.swirl.feel.Springs
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.add.captionStyle
import app.bitrig.swirl.ui.parts.Bar
import app.bitrig.swirl.ui.parts.TextButton
import app.bitrig.swirl.ui.parts.card
import app.bitrig.swirl.ui.parts.floats
import app.bitrig.swirl.ui.theme.isMaterial
import kotlinx.coroutines.delay

/** How long a change that's done stays, so that it can still be undone. */
private const val UNDO_TIME = 8_000L

/** How long it waits for a change the engine never began. What went wrong was shown already. */
private const val NEVER_BEGAN = 15_000L

/** What the notice says, which it keeps while it leaves. */
private class Shown(val serial: Long, val title: String, val detail: String, val progress: Double?, val action: String?, val act: () -> Unit)

/**
 * Follows the change to many transfers that was begun last: how far it got, a way to stop it while it runs, and Undo once it's done.
 * Material You has it as a snackbar above the bars, Swirl's own look as the capsule at the top that its other news come in.
 */
@Composable
fun BatchNews(app: AppModel, modifier: Modifier) {
  val started by BatchNotices.started.collectAsStateWithLifecycle()
  val state by app.swirl.categories.state.collectAsStateWithLifecycle()
  val haptics = LocalHaptics.current
  val store = app.swirl.categories
  val begun = started
  // The engine's answer names the batch, but its event can come first, so the new one is looked for among them.
  val status = begun?.let { notice -> notice.batch?.let { id -> state.batches.firstOrNull { it.id == id } } ?: newBatch(state.batches, notice.before) }
  val undo = if (begun?.isUndoing == true && status != null) undoOf(state.batches, status.id) else null
  val isDone = status?.isFinished == true
  var isHeld by remember { mutableStateOf(false) }
  LaunchedEffect(begun?.serial, status?.id) {
    if (begun != null && status != null && begun.batch == null) BatchNotices.found(begun.serial, status.id)
  }
  // Felt once, when it's true, and not when the button was touched.
  LaunchedEffect(begun?.serial, isDone) {
    if (begun == null || status == null || !isDone || begun.isUndoing) return@LaunchedEffect
    val (changed, failed) = status.outcome()
    if (failed > 0 && changed == 0) haptics.failure() else haptics.success()
  }
  // It goes by itself, but not while a finger is on it.
  LaunchedEffect(begun?.serial, status == null, isDone, begun?.isUndoing, undo?.isFinished, isHeld) {
    val notice = begun ?: return@LaunchedEffect
    if (isHeld) return@LaunchedEffect
    when {
      notice.isUndoing -> when (undo?.isFinished) {
        true -> {
          delay(2_000)
          BatchNotices.end(notice.serial)
        }
        null -> {
          delay(NEVER_BEGAN)
          BatchNotices.end(notice.serial)
        }
        false -> Unit
      }
      isDone -> {
        delay(UNDO_TIME)
        BatchNotices.end(notice.serial)
      }
      status == null -> {
        delay(NEVER_BEGAN)
        BatchNotices.end(notice.serial)
      }
    }
  }

  val working = stringResource(R.string.working)
  // Stopping and undoing are controlling the transfers, which a server that's shown now may not take from this device.
  val mayAct = mayMoveIntoCategories(app)
  val shown = begun?.let { notice ->
    when {
      notice.isUndoing -> Shown(
        notice.serial, notice.title, if (undo?.isFinished == true) stringResource(R.string.batch_undone) else working, undo?.takeIf { !it.isFinished }?.fraction, null) {}
      status == null -> Shown(notice.serial, notice.title, working, null, null) {}
      !status.isFinished -> Shown(
        notice.serial, notice.title, stringResource(R.string.of_amount, Format.number(status.done), Format.number(status.total)), status.fraction,
        if (mayAct) stringResource(R.string.stop) else null,
      ) { store.cancel(status.id) }
      else -> {
        val (changed, failed) = status.outcome()
        val detail = listOfNotNull(
          stringResource(R.string.stopped).takeIf { status.wasCancelled }, stringResource(R.string.batch_done, changed),
          if (failed > 0) stringResource(R.string.batch_failed, failed) else null).joinToString(" · ")
        Shown(notice.serial, notice.title, detail, null, if (status.canUndo && mayAct) stringResource(R.string.undo) else null) {
          haptics.select()
          BatchNotices.undoing(notice.serial)
          store.undo(status.id)
        }
      }
    }
  }
  var last by remember { mutableStateOf<Shown?>(null) }
  if (shown != null) last = shown
  val isStill = LocalReduceMotion.current
  val isMaterial = isMaterial
  AnimatedVisibility(
    shown != null, modifier,
    enter = if (isStill) fadeIn() else slideInVertically(Springs.medium()) { if (isMaterial) it else -it } + fadeIn(),
    exit = if (isStill) fadeOut() else slideOutVertically(Springs.medium()) { if (isMaterial) it else -it } + fadeOut(),
  ) {
    val words = last ?: return@AnimatedVisibility
    val gone = { BatchNotices.end(words.serial) }
    // The shadow needs room inside of what's animated.
    Box(if (isMaterial) Modifier.padding(horizontal = 12.dp, vertical = 8.dp) else Modifier.padding(horizontal = 24.dp).padding(bottom = 40.dp)) {
      key(words.serial) {
        Pushable(isFromTop = !isMaterial, gone, hold = { isHeld = it }) { if (isMaterial) MaterialNotice(words) else AppleNotice(words) }
      }
    }
  }
}

@Composable
private fun MaterialNotice(words: Shown) {
  Snackbar(
    Modifier.widthIn(max = 560.dp).semantics { liveRegion = LiveRegionMode.Polite },
    action = words.action?.let { label ->
      { androidx.compose.material3.TextButton(words.act, colors = ButtonDefaults.textButtonColors(contentColor = SnackbarDefaults.actionColor)) { Text(label) } }
    },
    shape = MaterialTheme.shapes.large,
  ) {
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
      Text(words.title, maxLines = 2, overflow = TextOverflow.Ellipsis)
      Text(words.detail, color = LocalContentColor.current.copy(alpha = 0.8f), style = MaterialTheme.typography.bodySmall)
      words.progress?.let { Bar(it, SnackbarDefaults.actionColor, Modifier.padding(top = 4.dp), isMoving = true) }
    }
  }
}

@Composable
private fun AppleNotice(words: Shown) {
  Row(
    Modifier.widthIn(max = 480.dp).floats(RoundedCornerShape(24.dp), card, isHigh = true)
      .padding(start = 20.dp, end = if (words.action != null) 8.dp else 20.dp, top = 10.dp, bottom = 10.dp).semantics { liveRegion = LiveRegionMode.Polite },
    Arrangement.spacedBy(12.dp), Alignment.CenterVertically,
  ) {
    Column(Modifier.weight(1f, fill = false), Arrangement.spacedBy(2.dp)) {
      Text(words.title, style = MaterialTheme.typography.labelLarge, maxLines = 2, overflow = TextOverflow.Ellipsis)
      Text(words.detail, color = MaterialTheme.colorScheme.onSurfaceVariant, style = captionStyle)
      words.progress?.let { Bar(it, MaterialTheme.colorScheme.primary, Modifier.padding(top = 4.dp).widthIn(min = 160.dp), isMoving = true) }
    }
    if (words.action != null) TextButton(words.act) { Text(words.action) }
  }
}
