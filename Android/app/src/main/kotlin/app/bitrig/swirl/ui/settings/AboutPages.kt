package app.bitrig.swirl.ui.settings

import android.content.Intent
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.SheetValue
import androidx.compose.material3.Text
import androidx.compose.material3.rememberBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import androidx.core.net.toUri
import app.bitrig.swirl.R
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.parts.ActionIcon
import app.bitrig.swirl.ui.parts.Group
import app.bitrig.swirl.ui.parts.Handle
import app.bitrig.swirl.ui.parts.ListPage
import app.bitrig.swirl.ui.parts.OutlinedButton
import app.bitrig.swirl.ui.parts.Row
import app.bitrig.swirl.ui.parts.canvas
import app.bitrig.swirl.ui.parts.readable
import app.bitrig.swirl.ui.parts.sheetPlace
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

private class Topic(val icon: Int, val title: Int, val detail: Int)

private val help = listOf(
  R.string.help_adding to listOf(
    Topic(R.drawable.ic_note_add, R.string.help_torrent_files, R.string.help_torrent_files_detail), Topic(R.drawable.ic_link, R.string.help_magnets, R.string.help_magnets_detail),
    Topic(R.drawable.ic_rss, R.string.help_feeds, R.string.help_feeds_detail), Topic(R.drawable.ic_video_library, R.string.help_media, R.string.help_media_detail),
    Topic(R.drawable.ic_share, R.string.help_share, R.string.help_share_detail)),
  R.string.help_gestures to listOf(
    Topic(R.drawable.ic_swipe, R.string.help_swipe, R.string.help_swipe_detail), Topic(R.drawable.ic_sign_touch, R.string.help_hold, R.string.help_hold_detail),
    Topic(R.drawable.ic_search, R.string.help_pull, R.string.help_pull_detail)),
  R.string.help_outside to listOf(
    Topic(R.drawable.ic_notification, R.string.help_live, R.string.help_live_detail), Topic(R.drawable.ic_turtle, R.string.help_tiles, R.string.help_tiles_detail),
    Topic(R.drawable.ic_sign_widgets, R.string.widgets, R.string.widgets_note)),
  R.string.help_slow to listOf(
    Topic(R.drawable.ic_sign_bandwidth, R.string.help_limits, R.string.help_limits_detail), Topic(R.drawable.ic_group, R.string.help_more_peers, R.string.help_more_peers_detail),
    Topic(R.drawable.ic_double_up, R.string.help_raise, R.string.help_raise_detail)),
)

@Composable
fun HelpPage(back: (() -> Unit)?, app: AppModel? = null) = ListPage(stringResource(Pane.help.title), back) {
  items(help) { (title, topics) ->
    Group(Modifier.readable(), stringResource(title)) { topics.forEach { topic -> row { Row(stringResource(topic.title), detail = stringResource(topic.detail), icon = topic.icon, iconColor = MaterialTheme.colorScheme.primary) } } }
  }
  // Help's report is this phone's own, also while a server is shown: the Advanced page has the server's.
  if (app != null) item { DiagnosticsGroup(app, isHere = true) }
}

/** @property file Which of the app's licence texts it has. */
private class Project(val name: String, val purpose: Int, val license: String, val icon: Int, val website: String, val file: String)

/** Only what's in this app. The Mac's and the iPhone's have others. */
private val projects = listOf(
  Project("yt-dlp", R.string.about_ytdlp, "Unlicense, GPLv3+", R.drawable.ic_arrow_circle_down, "https://github.com/yt-dlp/yt-dlp", "yt-dlp"),
  Project("FFmpeg", R.string.about_ffmpeg, "LGPLv3+", R.drawable.ic_movie, "https://ffmpeg.org", "FFmpeg"),
  Project("QuickJS-ng", R.string.about_quickjs, "MIT", R.drawable.ic_code, "https://github.com/quickjs-ng/quickjs", "QuickJS"),
  Project("Python", R.string.about_python, "PSF 2.0", R.drawable.ic_text_file, "https://www.python.org", "Python"),
  Project("OpenSSL", R.string.about_openssl, "Apache 2.0", R.drawable.ic_lock, "https://www.openssl.org", "OpenSSL"),
  Project("curl", R.string.about_curl, "curl", R.drawable.ic_cloud, "https://curl.se", "curl"),
  Project("Swift", R.string.about_swift, "Apache 2.0", R.drawable.ic_bolt, "https://swift.org", "Apache"),
  Project("Jetpack Compose, Media3, Glance", R.string.about_android, "Apache 2.0", R.drawable.ic_phone, "https://developer.android.com/jetpack", "Apache"),
  Project("Material Icons", R.string.about_icons, "Apache 2.0", R.drawable.ic_apps, "https://fonts.google.com/icons", "Apache"),
  Project("Inter", R.string.about_inter, "OFL 1.1", R.drawable.ic_draw, "https://rsms.me/inter", "Inter"),
  Project("Borel", R.string.about_borel, "OFL 1.1", R.drawable.ic_draw, "https://github.com/RosaWagner/Borel", "Borel"),
)

/** The open-source projects inside Swirl, with their licences. */
@Composable
fun OpenSourcePage(back: (() -> Unit)?) {
  val context = LocalContext.current
  var shown by remember { mutableStateOf<Project?>(null) }
  ListPage(stringResource(Pane.openSource.title), back) {
    item {
      Text(stringResource(R.string.open_source_header), Modifier.readable().padding(horizontal = 16.dp), MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyLarge)
    }
    item {
      Group(modifier = Modifier.readable(), footer = stringResource(R.string.open_source_thanks)) {
        projects.forEach { project ->
          row {
            Row(
              project.name, detail = stringResource(project.purpose), icon = project.icon, iconColor = MaterialTheme.colorScheme.primary,
              below = { OutlinedButton({ shown = project }, Modifier.padding(top = 4.dp)) { Text(project.license) } },
            ) {
              Row(verticalAlignment = Alignment.CenterVertically) {
                ActionIcon(R.drawable.ic_open_in_new, stringResource(R.string.open_website)) { Folders.start(context, Intent(Intent.ACTION_VIEW, project.website.toUri())) }
              }
            }
          }
        }
      }
    }
  }
  shown?.let { project ->
    ModalBottomSheet({ shown = null }, Modifier.sheetPlace(), sheetState = rememberBottomSheetState(SheetValue.Hidden, setOf(SheetValue.Hidden, SheetValue.Expanded)), containerColor = canvas, dragHandle = { Handle() }) {
      val lines by produceState(emptyList<String>(), project) {
        value = withContext(Dispatchers.IO) { context.assets.open("License-${project.file}.txt").bufferedReader().readText().paragraphs() }
      }
      Text(project.name, Modifier.padding(horizontal = 24.dp, vertical = 8.dp), style = MaterialTheme.typography.headlineSmallEmphasized)
      // Some of these are thousands of lines long, so only the visible ones are laid out.
      SelectionContainer(Modifier.weight(1f)) {
        LazyColumn(Modifier.padding(horizontal = 24.dp)) { items(lines) { Text(it, fontFamily = FontFamily.Monospace, style = MaterialTheme.typography.bodySmall) } }
      }
    }
  }
}

/** Lines that were broken for a terminal's width run on, so that they only break where the screen does. */
private fun String.paragraphs(): List<String> = replace(Regex("(?<=[^\\n]{56})\\n(?=[a-zA-Z(\"“])"), " ").lines()
