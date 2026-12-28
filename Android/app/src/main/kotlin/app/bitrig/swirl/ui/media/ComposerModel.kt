package app.bitrig.swirl.ui.media

import android.content.Context
import android.net.Uri
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.core.net.toUri
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.EngineException
import app.bitrig.swirl.engine.MediaInfo
import app.bitrig.swirl.engine.MediaKind
import app.bitrig.swirl.engine.MediaOptions
import app.bitrig.swirl.feel.Haptic
import app.bitrig.swirl.store.SaveLocation
import app.bitrig.swirl.system.Links
import app.bitrig.swirl.system.LocalMedia
import app.bitrig.swirl.system.PastedLinks
import app.bitrig.swirl.ui.AppModel
import java.io.File
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.joinAll
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext

/**
 * One pasted link and what became of it.
 * @property name What a file from another app is called. Its link says nothing to anyone.
 */
data class LinkEntry(val link: String, val info: MediaInfo? = null, val problem: String? = null, val name: String? = null) {
  val isLooking get() = info == null && problem == null
  val label get() = name ?: link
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
  /** Whether it was only a song that made it audio. */
  private var wasVideo = false

  val ready by derivedStateOf { links.filter { it.info != null } }
  val isLooking by derivedStateOf { links.any { it.isLooking } }
  /** What there is to choose from: one link's details, or several combined. */
  val info by derivedStateOf { ready.mapNotNull { it.info }.takeIf { it.isNotEmpty() }?.let(MediaInfo::combining) }

  fun start(app: AppModel) {
    if (this.app == null) options = app.swirl.prefs.values.mediaOptions
    this.app = app
    if (app.mediaFiles.isNotEmpty()) {
      val files = app.mediaFiles
      app.mediaFiles = emptyList()
      app.mediaDraft = ""
      receive(files)
    } else if (app.mediaDraft.isNotEmpty()) {
      val draft = app.mediaDraft
      app.mediaDraft = ""
      use(draft)
    }
  }

  fun type(new: String) {
    text = new
    // Different links need looking up again.
    if (links.isNotEmpty() && (hasFiles || PastedLinks(new).links != links.map { it.link })) reset()
  }

  private val hasFiles get() = links.any { it.name != null }

  private fun reset() {
    looking?.cancel()
    links.forEach(::letGo)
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
    // What was there before makes room for them.
    reset()
    text = found.links.joinToString("\n")
    note = if (found.hasOtherText) ComposerNote(R.string.only_links_used, false) else null
    looking?.cancel()
    links = found.links.map { LinkEntry(it) }
    looking = viewModelScope.launch {
      // A few at a time: each of them runs a copy of the downloader.
      val few = Semaphore(3)
      found.links.map { link -> launch { few.withPermit { check(link) } } }.joinAll()
      adapt()
    }
  }

  fun lookUp() {
    if (text.isNotBlank() && !hasFiles) use(text)
  }

  /** Films and songs from another app are looked at like links. Swirl keeps a copy of each until it's saved. */
  private fun receive(files: List<Uri>) {
    val app = app ?: return
    reset()
    looking = viewModelScope.launch {
      links = files.map { LinkEntry(it.toString(), name = app.name(it)) }
      text = links.joinToString("\n") { it.label }
      // One after the other: they can be large.
      for (uri in files) take(uri, links.firstOrNull { it.link == uri.toString() }?.name ?: continue)
      adapt()
    }
  }

  private suspend fun take(uri: Uri, name: String) {
    val app = app ?: return
    var kept: String? = null
    val found = try {
      val copy = withContext(Dispatchers.IO) { LocalMedia.copy(app.getApplication(), uri, name) }
      // The app may have only just been opened for this.
      val shared = app.swirl.withEngine("share") { media.share(copy.path) }
      kept = shared.link
      copy.parentFile?.delete()
      val info = withContext(Dispatchers.IO) { LocalMedia.info(File(shared.path)) } ?: app.swirl.media.info(shared.link)
      LinkEntry(shared.link, info, name = name)
    } catch (e: CancellationException) {
      kept?.let(app.swirl.media::unshare)
      throw e
    } catch (e: Exception) {
      kept?.let(app.swirl.media::unshare)
      LinkEntry(uri.toString(), problem = (e as? EngineException)?.message ?: app.localized.getString(R.string.couldnt_read_file), name = name)
    }
    links = links.map { if (it.link == uri.toString()) found else it }
  }

  /** A file that nothing was chosen for isn't kept. */
  private fun letGo(entry: LinkEntry) { if (entry.name != null && entry.info != null) app?.swirl?.media?.unshare(entry.link) }

  /** Keeps the last choice where these have it, or the closest smaller one. */
  private fun adapt() {
    val shown = info ?: return
    // A song has no choice, and the film after it has its own again.
    if (!shown.hasVideo && options.kind == MediaKind.video) {
      options = options.copy(kind = MediaKind.audio)
      wasVideo = true
    } else if (shown.hasVideo && wasVideo) {
      options = options.copy(kind = MediaKind.video)
      wasVideo = false
    }
    val height = options.maxHeight
    if (height != null && shown.choices.none { it.height == height }) options = options.copy(maxHeight = shown.choices.firstOrNull { it.height <= height }?.height)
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
    val name = links.firstOrNull { it.link == link }?.name
    links = links.map { if (it.link == link) LinkEntry(link, name = name) else it }
    viewModelScope.launch { if (name != null) take(link.toUri(), name) else check(link) }
  }

  fun remove(link: String) {
    links.firstOrNull { it.link == link }?.let(::letGo)
    links = links.filter { it.link != link }
    text = links.joinToString("\n") { it.label }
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
      text = links.joinToString("\n") { it.label }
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
