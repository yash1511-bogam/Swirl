package app.bitrig.swirl.ui.remote

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.store.EngineSettings
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.parts.AlertDialog
import app.bitrig.swirl.ui.parts.OutlinedTextField
import app.bitrig.swirl.ui.parts.TextButton

/**
 * The folders that the shown server's own settings name: its download folder, its unfinished folder, its categories' places, its watched
 * folders and where its backups go, with the folder of its automatic copies. They're where it already works, so they're offered first when a
 * path on it is asked for. Whether it lets this device name one is the server's to say.
 */
fun serverFolders(settings: EngineSettings, others: List<String> = emptyList()): List<String> {
  val categories = settings.categories.categories
  val named = listOf(settings.downloadFolderPath, settings.disk.unfinishedFolder.orEmpty(), settings.backupFolderPath) +
    categories.flatMap { listOfNotNull(it.place?.folder, it.unfinishedFolder) } + settings.watchedFolders.folders.mapNotNull { it.path } + others
  return named.map { it.trim() }.filter { isServerPath(it) }.distinct().take(MOST_PLACES)
}

/** Places offered at most. */
private const val MOST_PLACES = 12

/** The last part of a path on the server, for a folder's name. */
fun serverPathName(path: String): String = path.trim().trimEnd('/').substringAfterLast('/').ifEmpty { path.trim() }

/**
 * Asks for a path on the server that's shown, which this phone can't browse: typed, or one of its folders (`serverFolders`). A file's path
 * is typed whole, such as a backup's. The launcher takes what the field starts with.
 */
@Composable
fun rememberServerPathPicker(app: AppModel, isFile: Boolean = false, extra: List<String> = emptyList(), picked: (String) -> Unit): (String?) -> Unit {
  var start by remember { mutableStateOf<String?>(null) }
  start?.let { first ->
    val settings by app.settings.state.collectAsStateWithLifecycle()
    ServerPathDialog(app, first, isFile, serverFolders(settings, extra), { start = null }) { path ->
      start = null
      picked(path)
    }
  }
  return { first -> start = first ?: "" }
}

@Composable
private fun ServerPathDialog(app: AppModel, first: String, isFile: Boolean, places: List<String>, dismiss: () -> Unit, done: (String) -> Unit) {
  val server = app.swirl.remote.chosenServer?.name?.ifBlank { null } ?: stringResource(R.string.unknown)
  var path by remember { mutableStateOf(first) }
  val isValid = isServerPath(path) && (!isFile || !path.trim().endsWith("/"))
  AlertDialog(
    dismiss, { TextButton({ done(path.trim()) }, enabled = isValid) { Text(stringResource(R.string.choose_some)) } },
    dismissButton = { TextButton(dismiss) { Text(stringResource(R.string.cancel)) } },
    title = { Text(stringResource(if (isFile) R.string.remote_file_title else R.string.remote_folder_title, server)) },
    text = {
      // The dialog scrolls what it says by itself.
      Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Text(stringResource(if (isFile) R.string.remote_file_detail else R.string.remote_folder_detail))
        OutlinedTextField(
          path, { path = it.take(4_096) }, Modifier.fillMaxWidth(), label = { Text(stringResource(if (isFile) R.string.remote_file_label else R.string.remote_folder_label)) },
          placeholder = { Text("/") }, singleLine = true, keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, keyboardType = KeyboardType.Uri, imeAction = ImeAction.Done),
        )
        if (places.isNotEmpty()) {
          Text(stringResource(R.string.remote_places_there, server), color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.labelLarge)
          // Each one fills the field, where a file's name can follow.
          places.forEach { place ->
            Text(
              place, Modifier.fillMaxWidth().heightIn(min = 48.dp).clickable(role = Role.Button) { path = if (isFile) place.trimEnd('/') + "/" else place }.padding(vertical = 12.dp),
              color = MaterialTheme.colorScheme.primary, style = MaterialTheme.typography.bodyLarge,
            )
          }
        }
      }
    },
  )
}
