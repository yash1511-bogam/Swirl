package app.bitrig.swirl.ui.add

import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.CategorySuggestion
import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.engine.InspectedTorrent
import app.bitrig.swirl.engine.TorrentFile
import app.bitrig.swirl.system.Links
import app.bitrig.swirl.ui.AddOptions
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.categories.autoSkipped
import app.bitrig.swirl.ui.categories.location
import app.bitrig.swirl.ui.categories.magnetTrackerHosts
import app.bitrig.swirl.ui.categories.place
import app.bitrig.swirl.ui.categories.trackerHosts
import app.bitrig.swirl.ui.parts.ChoiceRow
import app.bitrig.swirl.ui.theme.isMaterial
import kotlinx.coroutines.CancellationException
import kotlinx.serialization.json.JsonArray

/** What's being added, for the rules to say which category it goes into. */
data class Adding(val name: String, val trackers: List<String>, val files: List<TorrentFile>? = null, val isPrivate: Boolean? = null) {
  companion object {
    fun of(torrent: InspectedTorrent) = Adding(torrent.name, trackerHosts(torrent.trackers), torrent.files, torrent.isPrivate)

    /** Only one link can be asked about. Several each get what the rules say about them as they're added. */
    fun of(links: List<String>) = links.singleOrNull()?.let { Adding(Links.name(it).orEmpty(), magnetTrackerHosts(it)) }
  }
}

/** The files as the engine's rules read them. */
private fun filesJson(list: List<TorrentFile>) = JsonArray(list.map { EngineClient.json("index" to it.index, "path" to it.path, "length" to it.length) })

/**
 * The category of what's being added: the one the rules choose, which is said below it, none, or one the person picks. The category's
 * place and the files it leaves out come with it, unless the person chose the place or those files themselves.
 */
@Composable
internal fun CategoryRow(app: AppModel, options: AddOptions, adding: Adding?, change: (AddOptions) -> Unit) {
  val store = app.swirl.categories
  val state by store.state.collectAsStateWithLifecycle()
  val settings = state.settings
  val categories = settings.categories
  var suggestion by remember(adding) { mutableStateOf<CategorySuggestion?>(null) }
  LaunchedEffect(adding, settings) {
    if (adding == null || categories.isEmpty()) {
      suggestion = null
      return@LaunchedEffect
    }
    suggestion = try {
      store.suggest(adding.name, adding.trackers, adding.files?.let(::filesJson), adding.isPrivate)
    } catch (e: CancellationException) {
      throw e
    } catch (e: Exception) {
      null
    }
  }
  val current by rememberUpdatedState(options)
  // The files the category left out by itself, which go back in when another one is chosen.
  var auto by remember(adding) { mutableStateOf(emptySet<Int>()) }
  val chosen = options.category
  LaunchedEffect(suggestion, chosen, settings) {
    val now = current
    val ruled = suggestion?.takeIf { it.decision == "category" }
    val target = if (chosen == null) ruled?.place() else settings.category(chosen)?.place?.location()
    val wanted = if (chosen == null) suggestion?.skipped?.toSet().orEmpty() else emptySet()
    val (skipped, left) = autoSkipped(now.skipped, auto, wanted)
    if (adding?.files != null) auto = left
    val next = now.copy(place = if (now.placeIsChosen) now.place else target ?: app.settings.downloadLocation, skipped = if (adding?.files != null) skipped else now.skipped)
    if (next != now) change(next)
  }
  if (categories.isEmpty()) return

  val ruled = suggestion?.takeIf { it.decision == "category" }?.category?.let { id -> categories.firstOrNull { it.id == id } }
  val detail = when {
    chosen != null -> null
    adding == null -> stringResource(R.string.rules_each)
    suggestion?.decision == "undecided" -> stringResource(R.string.rules_with_files)
    ruled != null -> stringResource(R.string.rules_choose, ruled.name)
    suggestion != null -> stringResource(R.string.rules_choose_none)
    else -> null
  }
  ChoiceRow(
    stringResource(R.string.watch_category), listOf<String?>(null, "") + categories.map { it.id }, chosen?.takeIf { it.isEmpty() || settings.category(it) != null },
    { id ->
      when (id) {
        null -> stringResource(R.string.chosen_by_rules)
        "" -> stringResource(R.string.no_category)
        else -> categories.firstOrNull { it.id == id }?.name.orEmpty()
      }
    }, detail = detail, icon = if (isMaterial) R.drawable.ic_folder else null,
  ) { change(options.copy(category = it)) }
}
