package app.bitrig.swirl.ui.media

import android.content.Context
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.MediaInfo
import app.bitrig.swirl.engine.MediaKind
import app.bitrig.swirl.engine.MediaOptions
import app.bitrig.swirl.feel.Haptic
import app.bitrig.swirl.store.SaveLocation
import app.bitrig.swirl.system.Links
import app.bitrig.swirl.system.PastedLinks
import app.bitrig.swirl.ui.AppModel
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.joinAll
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit

/** One pasted link and what became of it. */
data class LinkEntry(val link: String, val info: MediaInfo? = null, val problem: String? = null) {
  val isLooking get() = info == null && problem == null
}

data class ComposerNote(val text: Int, val isProblem: Boolean)

/** Looks up pasted links and holds the choices for them, also while the person is in another section. */
class ComposerModel : ViewModel() {
  private var app: AppModel? = null
  var text by mutableStateOf("")
    private set
  var links by mutableStateOf(emptyList<LinkEntry>())
    private set
  var note by mutableStateOf<ComposerNote?>(null)
    private set
  var options by mutableStateOf(MediaOptions())
  /** The place picked here, or null for the usual one. */
  var place by mutableStateOf<SaveLocation?>(null)
  private var looking: Job? = null

  val ready by derivedStateOf { links.filter { it.info != null } }
  val isLooking by derivedStateOf { links.any { it.isLooking } }
  /** What there is to choose from: one link's details, or several combined. */
  val info by derivedStateOf { ready.mapNotNull { it.info }.takeIf { it.isNotEmpty() }?.let(MediaInfo::combining) }

  fun start(app: AppModel) {
    if (this.app == null) options = app.swirl.prefs.values.mediaOptions
    this.app = app
    if (app.mediaDraft.isNotEmpty()) {
      text = app.mediaDraft
      app.mediaDraft = ""
      lookUp()
    }
  }

  fun type(new: String) {
    text = new
    // Different links need looking up again.
    if (links.isNotEmpty() && PastedLinks(new).links != links.map { it.link }) reset()
  }

  private fun reset() {
    looking?.cancel()
    if (isLooking) app?.swirl?.media?.cancelLookups()
    links = emptyList()
    note = null
  }

  fun clear() {
    text = ""
    reset()
  }

  /** Takes the links from some text and leaves everything else. */
  fun use(pasted: String?) {
    val found = PastedLinks(pasted.orEmpty())
    if (found.links.isEmpty()) {
      reset()
      app?.felt?.tryEmit(Haptic.Failure)
      note = ComposerNote(if (found.magnets.isNotEmpty()) R.string.thats_a_magnet else if (found.hasOtherText) R.string.no_web_links else R.string.nothing_to_paste, true)
      return
    }
    text = found.links.joinToString("\n")
    note = if (found.hasOtherText) ComposerNote(R.string.only_links_used, false) else null
    looking?.cancel()
    links = found.links.map { LinkEntry(it) }
    looking = viewModelScope.launch {
      // A few at a time: each of them runs a copy of the downloader.
      val few = Semaphore(3)
      found.links.map { link -> launch { few.withPermit { check(link) } } }.joinAll()
      val shown = info ?: return@launch
      if (!shown.hasVideo) options = options.copy(kind = MediaKind.audio)
      // Keep the last choice where these links have it, or the closest smaller one.
      val height = options.maxHeight
      if (height != null && shown.choices.none { it.height == height }) options = options.copy(maxHeight = shown.choices.firstOrNull { it.height <= height }?.height)
    }
  }

  fun lookUp() {
    if (text.isNotBlank()) use(text)
  }

  private suspend fun check(link: String) {
    val app = app ?: return
    val found = try {
      val info = app.swirl.media.info(link)
      if (info.isLive) LinkEntry(link, problem = app.getString(R.string.live_stream)) else LinkEntry(link, info)
    } catch (e: CancellationException) {
      throw e
    } catch (e: Exception) {
      LinkEntry(link, problem = e.localizedMessage ?: e.toString())
    }
    links = links.map { if (it.link == link) found else it }
  }

  fun retry(link: String) {
    links = links.map { if (it.link == link) LinkEntry(link) else it }
    viewModelScope.launch { check(link) }
  }

  fun remove(link: String) {
    links = links.filter { it.link != link }
    text = links.joinToString("\n") { it.link }
  }

  fun download() {
    val app = app ?: return
    val chosen = ready
    if (isLooking || chosen.isEmpty()) return
    app.place(place) { place ->
      for (entry in chosen) {
        val info = entry.info ?: continue
        app.swirl.media.add(entry.link, info, if (info.hasVideo) options else options.copy(kind = MediaKind.audio), place) { app.felt.tryEmit(Haptic.Success) }
      }
      app.swirl.prefs.update { copy(mediaOptions = options) }
      // Links that failed stay, so they can be read, fixed or tried again.
      links = links.filter { it.info == null }
      text = links.joinToString("\n") { it.link }
      note = null
    }
  }

  /** About how large it will be, if that's known. */
  fun size(info: MediaInfo): Long? {
    if (options.kind == MediaKind.video && info.entries.isEmpty()) return info.qualities.firstOrNull { options.maxHeight == null || it.height <= options.maxHeight!! }?.bytes?.takeIf { it > 0 }
    val rate = options.audioBitrate ?: return null
    val duration = info.duration ?: return null
    return if (options.kind == MediaKind.audio && options.audioFormat.hasBitrate) (duration * rate * 125).toLong() else null
  }

  fun paste(context: Context) = use(Links.clipboard(context))
}
