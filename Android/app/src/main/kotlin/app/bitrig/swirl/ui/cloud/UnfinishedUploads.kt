package app.bitrig.swirl.ui.cloud

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.UnfinishedLook
import app.bitrig.swirl.engine.UnfinishedUpload
import app.bitrig.swirl.system.Format
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.add.GroupTitle
import app.bitrig.swirl.ui.add.Line
import app.bitrig.swirl.ui.parts.AlertDialog
import app.bitrig.swirl.ui.parts.Card
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.LoadingIndicator
import app.bitrig.swirl.ui.parts.TextButton
import app.bitrig.swirl.ui.parts.readable

/**
 * Uploads that were begun in a connection and never finished, in Swirl's own look, as a card of its own. The service keeps their parts, and may
 * charge for them, until they're removed. Shown while Swirl knows of some, and once "Unfinished uploads" in the connection's menu asked the service.
 */
@Composable
internal fun UnfinishedCard(app: AppModel, account: String) {
  val state by app.swirl.unfinished.state.collectAsStateWithLifecycle()
  val look = state.accounts[account] ?: return
  Column(Modifier.fillMaxWidth().padding(bottom = 12.dp), Arrangement.spacedBy(8.dp)) {
    GroupTitle(stringResource(R.string.unfinished_uploads))
    Card(shape = RoundedCornerShape(20.dp)) {
      Note(look)
      look.uploads.forEach { upload ->
        Line(16.dp)
        UnfinishedRow(app, account, upload)
      }
      Line(16.dp)
      Actions(app, account, look, state.reviewing == account)
    }
  }
}

/** The same in Material's look. */
@Composable
internal fun UnfinishedGroup(app: AppModel, account: String) {
  val state by app.swirl.unfinished.state.collectAsStateWithLifecycle()
  val look = state.accounts[account] ?: return
  val isOpen = state.reviewing == account
  Group(Modifier.readable().padding(bottom = 12.dp), stringResource(R.string.unfinished_uploads)) {
    row { Note(look) }
    look.uploads.forEach { upload -> row { UnfinishedRow(app, account, upload) } }
    row { Actions(app, account, look, isOpen) }
  }
}

/** What they are, why it goes wrong when it does, or that nothing is left. */
@Composable
private fun Note(look: UnfinishedLook) = Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 12.dp), Arrangement.spacedBy(6.dp)) {
  val colors = MaterialTheme.colorScheme
  Text(stringResource(R.string.unfinished_parts_note), color = colors.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
  if (look.problem != null) Text(look.problem, color = colors.error, style = MaterialTheme.typography.bodySmall)
  if (look.uploads.isEmpty() && !look.isLooking && look.problem == null) Text(stringResource(R.string.unfinished_none), style = MaterialTheme.typography.bodyMedium)
  if (look.isAsked && !look.isComplete && look.uploads.isNotEmpty()) Text(stringResource(R.string.unfinished_more), color = colors.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
}

@Composable
private fun Actions(app: AppModel, account: String, look: UnfinishedLook, isOpen: Boolean) =
  Row(Modifier.fillMaxWidth().heightIn(min = 48.dp).padding(horizontal = 4.dp), Arrangement.spacedBy(4.dp), Alignment.CenterVertically) {
    if (look.isLooking) {
      val looking = stringResource(R.string.looking)
      LoadingIndicator(Modifier.padding(horizontal = 12.dp).size(24.dp).semantics { contentDescription = looking })
    } else {
      TextButton({ app.swirl.unfinished.look(account) }) { Text(stringResource(R.string.look_again)) }
    }
    Spacer(Modifier.weight(1f))
    if (look.uploads.any { it.isSwirls }) {
      TextButton({ app.swirl.unfinished.removeSwirls(account) }) { Text(stringResource(R.string.remove_swirls), color = MaterialTheme.colorScheme.error) }
    }
    if (isOpen) TextButton({ app.swirl.unfinished.close() }) { Text(stringResource(R.string.done)) }
  }

@Composable
private fun UnfinishedRow(app: AppModel, account: String, upload: UnfinishedUpload) {
  val colors = MaterialTheme.colorScheme
  var isConfirming by remember { mutableStateOf(false) }
  Row(Modifier.heightIn(min = 56.dp).padding(start = 16.dp, end = 4.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
    Column(Modifier.weight(1f).padding(vertical = 8.dp), Arrangement.spacedBy(4.dp)) {
      Text(upload.path, style = MaterialTheme.typography.bodyMedium, maxLines = 2, overflow = TextOverflow.MiddleEllipsis)
      Text(detail(upload), color = colors.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
    }
    if (upload.isRemoving) {
      val removing = stringResource(R.string.removing)
      LoadingIndicator(Modifier.padding(horizontal = 12.dp).size(24.dp).semantics { contentDescription = removing })
    } else {
      TextButton({ if (upload.isSwirls) app.swirl.unfinished.remove(account, upload.id) else isConfirming = true }) { Text(stringResource(R.string.remove)) }
    }
  }
  // One that another app began may still be on its way.
  if (isConfirming) AlertDialog(
    { isConfirming = false },
    {
      TextButton({
        isConfirming = false
        app.swirl.unfinished.remove(account, upload.id)
      }) { Text(stringResource(R.string.remove), color = colors.error) }
    },
    dismissButton = { TextButton({ isConfirming = false }) { Text(stringResource(R.string.cancel)) } },
    title = { Text(stringResource(R.string.remove_one_title, upload.name)) },
    text = { Text(stringResource(R.string.unfinished_remove_other)) },
  )
}

/** Who began it, when, how much the service keeps, and when it drops it by itself. */
@Composable
private fun detail(upload: UnfinishedUpload): String = buildList {
  add(stringResource(if (upload.isSwirls) R.string.started_by_swirl else R.string.started_by_another_app))
  upload.started?.let { add(stringResource(R.string.unfinished_begun, Format.moment(it))) }
  upload.stored?.let { add(stringResource(if (upload.isAtLeast) R.string.unfinished_kept_at_least else R.string.unfinished_kept, Format.bytes(it))) }
  upload.expires?.let { add(stringResource(R.string.unfinished_expires, Format.day(it))) }
}.joinToString(" · ")
