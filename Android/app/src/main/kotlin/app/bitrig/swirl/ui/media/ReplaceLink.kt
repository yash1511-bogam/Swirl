package app.bitrig.swirl.ui.media

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.EngineException
import app.bitrig.swirl.engine.WebDownload
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.add.MainButton
import app.bitrig.swirl.ui.add.Note
import app.bitrig.swirl.ui.add.captionStyle
import app.bitrig.swirl.ui.parts.LoadingIndicator
import app.bitrig.swirl.ui.parts.OutlinedTextField
import app.bitrig.swirl.ui.parts.Sheet
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

/**
 * A new address for a download's file, such as one from the website once its link expired, in both looks. The engine only takes it
 * once it shows the same file (`web.replaceLink`), and then the download goes on where it stopped; otherwise the sheet says why, and
 * nothing changes.
 */
@Composable
internal fun ReplaceLinkSheet(app: AppModel, download: WebDownload, dismiss: () -> Unit) {
  val haptics = LocalHaptics.current
  val scope = rememberCoroutineScope()
  var link by rememberSaveable(download.id) { mutableStateOf("") }
  var isChecking by remember { mutableStateOf(false) }
  var problem by remember { mutableStateOf<String?>(null) }
  val replace: () -> Unit = replace@{
    if (link.isBlank() || isChecking) return@replace
    isChecking = true
    problem = null
    scope.launch {
      try {
        // The person put it in the field, so it may be in the same network.
        app.swirl.web.replaceLink(download.id, link.trim())
        haptics.success()
        dismiss()
      } catch (e: CancellationException) {
        throw e
      } catch (e: Exception) {
        problem = (e as? EngineException)?.message ?: e.localizedMessage
        haptics.failure()
      } finally {
        isChecking = false
      }
    }
  }
  Sheet(stringResource(R.string.web_replace_link_title), dismiss, bottom = {
    MainButton(stringResource(R.string.web_replace), R.drawable.ic_add_link, link.isNotBlank() && !isChecking, act = replace)
  }) {
    if (download.state == WebDownload.State.failed) download.error?.let { Note(it, isWarning = true) }
    OutlinedTextField(
      link, { link = it }, Modifier.fillMaxWidth(), enabled = !isChecking, label = { Text(stringResource(R.string.web_new_link)) },
      placeholder = { Text(stringResource(R.string.web_new_link_prompt)) }, singleLine = true,
      keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, keyboardType = KeyboardType.Uri, imeAction = ImeAction.Done),
      keyboardActions = KeyboardActions(onDone = { replace() }))
    Note(stringResource(R.string.web_replace_link_note))
    Text(stringResource(R.string.web_current_link), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
    SelectionContainer { Text(download.url, color = MaterialTheme.colorScheme.onSurfaceVariant, style = captionStyle, maxLines = 4, overflow = TextOverflow.Ellipsis) }
    if (isChecking) Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
      LoadingIndicator(Modifier.size(28.dp))
      Text(stringResource(R.string.web_checking_new_link), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium)
    }
    problem?.let { Note(it, isProblem = true) }
  }
}
