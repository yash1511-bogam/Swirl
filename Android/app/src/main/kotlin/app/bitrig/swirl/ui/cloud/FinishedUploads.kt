package app.bitrig.swirl.ui.cloud

import androidx.annotation.DrawableRes
import androidx.annotation.StringRes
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
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.FinishedUpload
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.add.GroupTitle
import app.bitrig.swirl.ui.add.Line
import app.bitrig.swirl.ui.parts.Card
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.LoadingIndicator
import app.bitrig.swirl.ui.parts.TextButton
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.theme.LocalStatusColors

/** What's shown for how sure it is that a file in the cloud arrived whole, or null for something this app doesn't know. */
@StringRes
internal fun checkTitle(check: String?): Int? = when (check) {
  "checked" -> R.string.check_checked
  "sizeMatches" -> R.string.check_size_matches
  "notChecked" -> R.string.check_not_checked
  else -> null
}

/** What it means, for TalkBack. */
@StringRes
private fun checkDetail(check: String): Int = when (check) {
  "checked" -> R.string.check_checked_detail
  "sizeMatches" -> R.string.check_size_matches_detail
  else -> R.string.check_not_checked_detail
}

@DrawableRes
private fun checkIcon(check: String): Int = when (check) {
  "checked" -> R.drawable.ic_check_circle
  "sizeMatches" -> R.drawable.ic_info
  else -> R.drawable.ic_help
}

/** The files from this device that arrived in a connection, in Material's look. */
@Composable
internal fun FinishedGroup(app: AppModel, account: String, items: List<FinishedUpload>) {
  val isHere = isThisPhone(app)
  Group(Modifier.readable().padding(bottom = 12.dp), stringResource(R.string.uploaded_files)) {
    items.forEach { item -> row { FinishedRow(app, item, isHere) } }
    if (isHere) row { ClearRow(app, account) }
  }
}

/** The same in Swirl's own look, as a card of its own. */
@Composable
internal fun FinishedCard(app: AppModel, account: String, items: List<FinishedUpload>) {
  val isHere = isThisPhone(app)
  Column(Modifier.fillMaxWidth().padding(bottom = 12.dp), Arrangement.spacedBy(8.dp)) {
    Row(verticalAlignment = Alignment.CenterVertically) {
      GroupTitle(stringResource(R.string.uploaded_files), Modifier.weight(1f))
      if (isHere) TextButton({ app.swirl.cloud.clearUploads(account) }) { Text(stringResource(R.string.clear)) }
    }
    Card(shape = RoundedCornerShape(20.dp)) {
      items.forEachIndexed { index, item ->
        if (index > 0) Line(16.dp)
        FinishedRow(app, item, isHere)
      }
    }
  }
}

/** Whether the screens show this phone. A server keeps its own list of what arrived, which only it forgets or reads back. */
@Composable
private fun isThisPhone(app: AppModel): Boolean {
  val shownServer by app.swirl.remote.chosen.collectAsStateWithLifecycle()
  return shownServer == null
}

@Composable
private fun ClearRow(app: AppModel, account: String) = Row(Modifier.fillMaxWidth().padding(horizontal = 4.dp)) {
  TextButton({ app.swirl.cloud.clearUploads(account) }) { Text(stringResource(R.string.clear)) }
}

@Composable
private fun FinishedRow(app: AppModel, item: FinishedUpload, canCompare: Boolean) {
  val colors = MaterialTheme.colorScheme
  Row(Modifier.heightIn(min = 56.dp).padding(start = 16.dp, end = 4.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
    Column(Modifier.weight(1f).padding(vertical = 8.dp), Arrangement.spacedBy(4.dp)) {
      Text(item.name, style = MaterialTheme.typography.bodyMedium, maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
      val title = checkTitle(item.verification)
      if (item.problem != null) Text(item.problem, color = colors.error, style = MaterialTheme.typography.bodySmall)
      else if (title != null) {
        val detail = stringResource(checkDetail(item.verification))
        Row(Modifier.semantics(mergeDescendants = true) { stateDescription = detail }, Arrangement.spacedBy(4.dp), Alignment.CenterVertically) {
          Icon(
            painterResource(checkIcon(item.verification)), null, Modifier.size(16.dp),
            if (item.verification == "checked") LocalStatusColors.current.upload else colors.onSurfaceVariant)
          Text(stringResource(title), color = colors.onSurfaceVariant, style = MaterialTheme.typography.bodySmall)
        }
      }
    }
    if (item.isComparing) {
      val comparing = stringResource(R.string.comparing)
      LoadingIndicator(Modifier.size(24.dp).semantics { contentDescription = comparing })
    } else if (item.canCompare && canCompare) {
      TextButton({ app.swirl.cloud.compareUpload(item.id) }) { Text(stringResource(R.string.compare)) }
    }
  }
}
