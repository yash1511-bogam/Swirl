package app.bitrig.swirl.ui.remote

import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.res.stringResource
import app.bitrig.swirl.R
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.parts.TextDialog

/**
 * Asks for a folder on the server that's shown, which this phone can't browse: its path is typed, and the server checks it against the
 * folders it lets other devices name (Docs/REMOTE.md, "Folders"). Its download folder is offered first. Gives back the path, or null.
 */
@Composable
fun rememberServerFolderPicker(app: AppModel, picked: (String?) -> Unit): () -> Unit {
  var start by remember { mutableStateOf<String?>(null) }
  start?.let { suggestion ->
    val server = app.swirl.remote.chosenServer?.name?.ifBlank { null } ?: stringResource(R.string.unknown)
    TextDialog(
      stringResource(R.string.remote_folder_title, server), suggestion, stringResource(R.string.remote_folder_label), stringResource(R.string.choose_some),
      dismiss = {
        start = null
        picked(null)
      },
      detail = stringResource(R.string.remote_folder_detail), hint = "/", isValid = ::isServerPath,
    ) { path ->
      start = null
      picked(path)
    }
  }
  return { start = app.settings.values.downloadFolderPath.ifBlank { "/" } }
}

/** Only a whole path names a folder there, as the server reads it. The server says itself whether it allows it. */
fun isServerPath(text: String): Boolean {
  val path = text.trim()
  return path.startsWith("/") && path.toByteArray(Charsets.UTF_8).size <= 4_096 && '\u0000' !in path
}
