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

/**
 * Looks up pasted links and holds the choices for them, also while the person is in another section. What they are is found out
 * first (`WebDraft`): video and audio are looked up here as before, files, a page's files and torrents have choices of their own.
 */
class ComposerModel : ViewModel() {
  private var app: AppModel? = null
  /** What the links are, and the choices for those that aren't video or audio. */
  val web = WebDraft()
  /** The text as it was looked at, so that other text is looked at again. */
  private var lookedAt = ""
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
  /** Video and audio, or nothing found out yet: the media downloader's choices are shown. */
  val isMedia get() = !web.isStarted || web.handler == "media"
  /** While there are choices to make, everything else is out of the way. */
  val isComposing get() = links.isNotEmpty() || web.isStarted

  fun start(app: AppModel) {
    if (this.app == null) options = app.swirl.prefs.values.mediaOptions
    this.app = app
    // Pages whose files are chosen by kind are shown here.
    app.swirl.web.showsOffers = true
    if (app.mediaFiles.isNotEmpty()) {
      val files = app.mediaFiles
      app.mediaFiles = emptyList()
      app.mediaDraft = ""
      receive(files)
    } else if (app.linksDraft.isNotEmpty()) {
      // Links that are asked about first, such as from the sheet for magnet links.
      val draft = app.linksDraft
      app.linksDraft = ""
      use(draft, typed = true)
    } else if (app.mediaDraft.isNotEmpty()) {
      // What comes this way was found to be video or audio already.
      val draft = app.mediaDraft
      app.mediaDraft = ""
      use(draft, asMedia = true)
    }
  }

  fun type(new: String) {
    text = new
    // Different links need looking up again.
    if (web.isStarted) {
      if (new.trim() != lookedAt) reset()
    } else if (links.isNotEmpty() && (hasFiles || PastedLinks(new).links != links.map { it.link })) {
      reset()
    }
  }

  private val hasFiles get() = links.any { it.name != null }

  private fun reset() {
    looking?.cancel()
    links.forEach(::letGo)
    if (isLooking) app?.swirl?.media?.cancelLookups()
    links = emptyList()
    note = null
    web.reset()
  }

  fun clear() {
    text = ""
    lookedAt = ""
    reset()
  }

  /**
   * Takes the links from some text and leaves everything else.
   * @param asMedia For links that were found to be video or audio already, which go to the media downloader as before.
   * @param typed Whether the person put the link in the field themselves, rather than with Paste.
   */
  fun use(pasted: String?, asMedia: Boolean = false, typed: Boolean = false) {
    val pastedText = pasted.orEmpty()
    val found = PastedLinks(pastedText)
    if (asMedia || found.links.isEmpty() && found.magnets.isEmpty() && "://" !in pastedText) return useAsMedia(found)
    val app = app ?: return
    reset()
    text = pastedText.trim()
    lookedAt = text
    looking = viewModelScope.launch {
      when (web.start(pastedText, typed, app.swirl.web)) {
        null -> {
          app.felt.tryEmit(Haptic.Failure)
          note = ComposerNote(if (found.hasOtherText) R.string.no_links_at_all else R.string.nothing_to_paste, true)
        }
        "media" -> goOnAsMedia(found)
      }
    }
  }

  /** Takes the links as something else than what they were found to be. */
  fun take(kind: String) {
    val app = app ?: return
    val wasMedia = web.handler == "media"
    viewModelScope.launch {
      web.choose(kind, app.swirl.web)
      if (web.handler == "media" && !wasMedia) {
        goOnAsMedia(PastedLinks(web.source))
      } else if (web.handler != "media" && wasMedia) {
        looking?.cancel()
        links.forEach(::letGo)
        if (isLooking) app.swirl.media.cancelLookups()
        links = emptyList()
        note = null
      }
    }
  }

  /** Files, a page's files or torrents, the way the person chose them. */
  fun addFiles() {
    val app = app ?: return
    if (!web.canAdd) return
    val add: (SaveLocation?) -> Unit = { place ->
      viewModelScope.launch {
        if (web.add(app, place)) {
          app.felt.tryEmit(Haptic.Success)
          clear()
        } else {
          app.felt.tryEmit(Haptic.Failure)
        }
      }
    }
    // Asked where to save only where the person wants that, and no category of their choice decides it.
    if (web.handler == "torrents" || web.place != null || web.category != null) add(web.place)
    else app.place(null) { add(if (it == app.settings.downloadLocation) null else it) }
  }

  /** The media downloader looks the links up, as it always did. */
  private fun goOnAsMedia(found: PastedLinks) {
    if (found.links.isEmpty()) {
      app?.felt?.tryEmit(Haptic.Failure)
      note = ComposerNote(R.string.no_web_links, true)
      return
    }
    text = found.links.joinToString("\n")
    lookedAt = text
    note = if (found.hasOtherText) ComposerNote(R.string.only_links_used, false) else null
    lookUpMedia(found.links)
  }

  /** Links the media downloader was chosen for already, as before. */
  private fun useAsMedia(found: PastedLinks) {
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
    lookUpMedia(found.links)
  }

  private fun lookUpMedia(found: List<String>) {
    looking?.cancel()
    links = found.map { LinkEntry(it) }
    looking = viewModelScope.launch {
      // A few at a time: each of them runs a copy of the downloader.
      val few = Semaphore(3)
      found.map { link -> launch { few.withPermit { check(link) } } }.joinAll()
      adapt()
    }
  }

  fun lookUp() {
    if (text.isNotBlank() && !hasFiles) use(text, typed = true)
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
    lookedAt = text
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
      lookedAt = text
      note = null
      if (links.isEmpty()) web.reset()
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
