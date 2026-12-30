package app.bitrig.swirl.ui

import android.app.Application
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.OpenableColumns
import android.util.Base64
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshots.Snapshot
import androidx.core.content.IntentCompat
import androidx.core.net.toUri
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.SavedStateHandle
import androidx.lifecycle.viewModelScope
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.CloudLocation
import app.bitrig.swirl.engine.EngineException
import app.bitrig.swirl.engine.FeedItem
import app.bitrig.swirl.engine.InspectedTorrent
import app.bitrig.swirl.engine.MediaItem
import app.bitrig.swirl.engine.Torrent
import app.bitrig.swirl.engine.TransferPriority
import app.bitrig.swirl.feel.Haptic
import app.bitrig.swirl.service.Background
import app.bitrig.swirl.store.Problem
import app.bitrig.swirl.store.SaveLocation
import app.bitrig.swirl.store.SortKey
import app.bitrig.swirl.store.Swirl
import app.bitrig.swirl.store.Tab
import app.bitrig.swirl.system.Folders
import app.bitrig.swirl.system.Languages
import app.bitrig.swirl.system.Links
import app.bitrig.swirl.system.LocalMedia
import app.bitrig.swirl.system.PastedLinks
import app.bitrig.swirl.system.readUpTo
import app.bitrig.swirl.ui.welcome.LogoFilm
import app.bitrig.swirl.widget.Widgets
import java.io.File
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

/** Sheets that come up from the bottom, one at a time. */
sealed interface SheetContent {
  data class Magnet(val text: String = "") : SheetContent
  data class Torrent(val torrent: InspectedTorrent) : SheetContent
  data object Create : SheetContent
  data class Feed(val url: String = "") : SheetContent
  data object Overview : SheetContent
  data object Filters : SheetContent
  data object Sort : SheetContent
  /** Everything that can be done with these transfers. */
  data class Actions(val ids: Set<String>) : SheetContent
  data class Labels(val ids: Set<String>) : SheetContent
}

data class RemovalRequest(val ids: Set<String>, val deleteData: Boolean)

/** How to add something. */
data class AddOptions(
  val place: SaveLocation,
  val startNow: Boolean = true,
  val sequential: Boolean = false,
  val priority: TransferPriority = TransferPriority.normal,
  val skipped: Set<Int> = emptySet(),
  /** Of single files, where it isn't the usual one. */
  val filePriorities: Map<Int, Int> = emptyMap(),
  val labels: List<String> = emptyList(),
)

/** What the interface shows: the section, open pages, selection and what's being added. */
class AppModel(application: Application, private val saved: SavedStateHandle) : AndroidViewModel(application) {
  val swirl = Swirl.get(application)
  val transfers = swirl.transfers
  val settings = swirl.settings
  val logoFilm = LogoFilm()
  // In the app's own language, also before Android 13.
  private val context: Context get() = Languages.wrap(getApplication())
  /** Speaks the language chosen for the app. */
  val localized get() = context

  /** Changes how the app and its widgets look. */
  fun setMaterialYou(isOn: Boolean) {
    swirl.prefs.update { copy(usesMaterialYou = isOn) }
    viewModelScope.launch { Widgets.refresh(getApplication()) }
  }

  fun getString(id: Int) = context.getString(id)

  // Where the person is

  private var shownTab by mutableStateOf(saved.get<String>("tab")?.let { name -> Tab.entries.firstOrNull { it.name == name } } ?: swirl.prefs.values.firstTab)
  var tab: Tab
    get() = shownTab
    set(value) {
      if (value != shownTab) endSelecting()
      shownTab = value
      saved["tab"] = value.name
    }

  /** Open pages, such as "transfer/…" and "settings/queue", the last one on top. */
  val pages = mutableStateListOf<String>().apply { saved.get<ArrayList<String>>("pages")?.let(::addAll) }

  /** The page that opened by itself, because there was room for it beside the list. It goes again when there's none. */
  var byItself by mutableStateOf(saved.get<String>("byItself"))
    private set

  private fun mark(page: String?) {
    byItself = page
    saved["byItself"] = page
  }

  /** Opens the first page while nobody has chosen one. */
  fun openByItself(page: String) {
    if (pages.isNotEmpty()) return
    pages.add(page)
    saved["pages"] = ArrayList(pages)
    mark(page)
  }

  /**
   * Opens a page beside its list, in place of the one that's there.
   * @param canClose Whether touching the one that's open closes it again.
   */
  fun openBeside(page: String, canClose: Boolean) = Snapshot.withMutableSnapshot {
    val isOpen = pages.lastOrNull() == page
    if (isOpen && !canClose) return@withMutableSnapshot
    while (pages.isNotEmpty()) back()
    if (!isOpen) open(page)
  }

  fun open(page: String) {
    mark(null)
    if (pages.lastOrNull() == page) return
    pages.remove(page)
    pages.add(page)
    if (page.startsWith("transfer/")) Background.opened(getApplication(), page.substringAfter('/'))
    saved["pages"] = ArrayList(pages)
  }

  fun back() {
    if (pages.removeLastOrNull() == byItself) mark(null)
    saved["pages"] = ArrayList(pages)
  }

  /** Opens the page of the transfer at a place in the list, such as "transfer/0", once there is one. For tests. */
  internal fun openSoon(page: String) {
    val index = page.substringAfter('/').toIntOrNull() ?: return open(page)
    viewModelScope.launch { open("transfer/" + transfers.state.first { it.torrents.size > index }.torrents[index].id) }
  }

  /** Goes to the start of a section, wherever the person is. */
  fun show(tab: Tab, page: String? = null) {
    Snapshot.withMutableSnapshot {
      pages.clear()
      this.tab = tab
      page?.let(pages::add)
    }
    saved["pages"] = ArrayList(pages)
  }

  var sheet by mutableStateOf<SheetContent?>(null)
  var removal by mutableStateOf<RemovalRequest?>(null)
  /** What just happened, to be felt. Results come from here, once they're true, rather than from the button. */
  val felt = MutableSharedFlow<Haptic>(extraBufferCapacity = 8)
  /** Short news at the bottom of the screen. */
  val news = MutableSharedFlow<String>(extraBufferCapacity = 4)

  // The transfers that are shown

  var filter by mutableStateOf<Filter>(Filter.Kind.All)
  var isSearching by mutableStateOf(false)
  var query by mutableStateOf("")

  fun shown(all: List<Torrent>, sort: SortKey, isReversed: Boolean): List<Torrent> {
    val words = if (isSearching) query.trim() else ""
    return all.filter { torrent ->
      filter.matches(torrent) && (words.isEmpty() || torrent.name.contains(words, true) || torrent.labels.any { it.contains(words, true) } || torrent.id.startsWith(words, true))
    }.sorted(sort, isReversed)
  }

  /** The section of the last transfer that was open, which the next one starts with. */
  var lastSection = 0
  /** How far each part of a transfer's page is scrolled. A foldable that's opened shows the page beside the list, which is another one. */
  val partPlaces = mutableMapOf<String, IntArray>()

  // Selecting

  var selection by mutableStateOf(emptySet<String>())
  /** What was selected when two fingers came down. */
  var selectionBefore = emptySet<String>()
  val isSelecting get() = selection.isNotEmpty()
  fun toggle(id: String) { selection = if (id in selection) selection - id else selection + id }
  fun endSelecting() { selection = emptySet() }

  // Removing

  fun requestRemoval(ids: Set<String>, deleteData: Boolean = false) {
    if (ids.isEmpty()) return
    if (settings.values.confirmRemoval || deleteData) removal = RemovalRequest(ids, deleteData)
    // An unfinished file in the cloud goes either way: nothing could continue it.
    else remove(ids, isInCloud(ids))
  }

  /** @param withFiles Everything they downloaded goes, too, wherever it is. */
  fun remove(ids: Set<String>, deleteData: Boolean, withFiles: Boolean = false) {
    selection = selection - ids
    // The page of something that's gone has nothing to show.
    pages.removeAll { page -> ids.any { page == "transfer/$it" } }
    saved["pages"] = ArrayList(pages)
    if (withFiles) transfers.removeWithFiles(ids) else transfers.remove(ids, deleteData)
  }

  /** A download whose file is in the cloud, while it's asked whether that should go, too. */
  var mediaRemoval by mutableStateOf<MediaItem?>(null)

  fun requestRemoval(item: MediaItem) {
    if (item.state == MediaItem.State.finished && item.cloud != null) mediaRemoval = item else swirl.media.remove(item.id)
  }

  /** Whether files of any of these are in the cloud. */
  fun reachesCloud(ids: Set<String>) = transfers.state.value.torrents.any { it.id in ids && it.destination != null }

  /** Whether these went to the cloud, so there's nothing of them on this device. */
  fun isInCloud(ids: Set<String>): Boolean {
    val chosen = transfers.state.value.torrents.filter { it.id in ids }
    return chosen.isNotEmpty() && chosen.all { it.destination != null }
  }

  // Adding

  /** A link waiting to be looked up in Video & Audio. */
  var mediaDraft by mutableStateOf("")
  /** Films and songs from another app, waiting for the same. */
  var mediaFiles by mutableStateOf(emptyList<Uri>())
  /** Goes up to bring the link field into focus. */
  var mediaRequest by mutableIntStateOf(0)
  var asksForLink = false
    private set
  /** Set while a folder has to be picked before something can start. */
  var folderRequest by mutableStateOf<((String?) -> Unit)?>(null)
  private val waiting = ArrayDeque<InspectedTorrent>()

  /** @param asks Whether there's nothing yet, and a link has to be typed. */
  fun downloadMedia(link: String = "", asks: Boolean = link.isEmpty()) {
    mediaDraft = link
    asksForLink = asks
    mediaRequest++
    show(Tab.media)
  }

  /** What another app or a notification asked for. */
  fun handle(intent: Intent) {
    // Only the engine knows where downloads go. Before it has run for the first time, that isn't known.
    if (settings.values.values.isEmpty()) {
      viewModelScope.launch {
        withTimeoutOrNull(30_000) { settings.state.first { it.values.isNotEmpty() } }
        act(intent)
      }
    } else act(intent)
  }

  private fun act(intent: Intent) {
    when (intent.action) {
      Intent.ACTION_VIEW -> intent.data?.let(::open)
      Intent.ACTION_SEND -> {
        val file = IntentCompat.getParcelableExtra(intent, Intent.EXTRA_STREAM, Uri::class.java)
        if (file != null) receive(listOf(file), intent.type)
        else if (!openText(listOfNotNull(intent.getStringExtra(Intent.EXTRA_TEXT), intent.getStringExtra(Intent.EXTRA_SUBJECT)).joinToString("\n"))) nothingShared()
      }
      Intent.ACTION_SEND_MULTIPLE -> receive(IntentCompat.getParcelableArrayListExtra(intent, Intent.EXTRA_STREAM, Uri::class.java).orEmpty(), intent.type)
      // Any app can send these. They show something, or ask, but never change anything by themselves.
      Actions.SHOW_TRANSFER -> intent.getStringExtra(Actions.ID)?.takeIf { id -> id.all { it.isLetterOrDigit() } }?.let { show(Tab.transfers, "transfer/$it") }
      Actions.SHOW_MEDIA -> show(Tab.media)
      Actions.PASTE -> paste(asks = true)
      Actions.ADD_MAGNET -> sheet = SheetContent.Magnet()
      Actions.ADD_MEDIA -> downloadMedia()
    }
  }

  fun open(uri: Uri) {
    when (uri.scheme?.lowercase()) {
      "magnet" -> openMagnets(listOf(uri.toString()))
      "http", "https" -> openWeb(uri.toString())
      "content", "file" -> viewModelScope.launch {
        val name = name(uri)
        try {
          val data = withContext(Dispatchers.IO) {
            if (isOwn(uri)) throw SecurityException("It's one of the app's own files")
            context.contentResolver.openInputStream(uri)!!.use { it.readUpTo(Links.LARGEST) }
          }
          enqueue(data)
        } catch (e: Exception) {
          report(R.string.couldnt_open, e, name)
        }
      }
    }
  }

  /** Films and songs from another app go to Video & Audio, where their format can be chosen, and everything else is taken for torrents. */
  private fun receive(files: List<Uri>, type: String?) {
    if (files.isEmpty()) return nothingShared()
    viewModelScope.launch {
      // Another app could name one that only Swirl may read, to have it saved where it can read it, too.
      if (withContext(Dispatchers.IO) { files.any(::isOwn) }) return@launch nothingShared()
      val kinds = files.map { it to withContext(Dispatchers.IO) { runCatching { context.contentResolver.getType(it) }.getOrNull() ?: type } }
      val (media, others) = kinds.partition { (file, kind) -> LocalMedia.isMedia(kind, name(file)) }
      others.forEach { open(it.first) }
      if (media.isEmpty()) return@launch
      mediaFiles = media.map { it.first }
      downloadMedia(asks = false)
    }
  }

  /** Whether something is in the app's own folders, which no other app has any business with. */
  private fun isOwn(uri: Uri): Boolean = when (uri.scheme?.lowercase()) {
    "file" -> runCatching { File(uri.path.orEmpty()).canonicalPath }.getOrDefault("/").let { path -> listOf(context.dataDir, context.createDeviceProtectedStorageContext().dataDir).any { path.startsWith(it.canonicalPath + "/") } }
    "content" -> uri.authority.orEmpty().substringAfter('@').startsWith(context.packageName)
    else -> false
  }

  /** What another app shared had nothing in it for Swirl. */
  private fun nothingShared() {
    felt.tryEmit(Haptic.Failure)
    news.tryEmit(context.getString(R.string.nothing_shared))
  }

  suspend fun name(uri: Uri): String = withContext(Dispatchers.IO) {
    runCatching {
      context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { if (it.moveToFirst()) it.getString(0) else null }
    }.getOrNull() ?: uri.lastPathSegment.orEmpty()
  }

  /** @param asks Whether options are shown even if they usually aren't. */
  fun paste(asks: Boolean = false) {
    val text = Links.clipboard(context)
    if (text == null || !openText(text, asks)) {
      felt.tryEmit(Haptic.Failure)
      news.tryEmit(context.getString(R.string.nothing_to_paste))
    }
  }

  /** @return Whether there was a link in it. */
  fun openText(text: String, asks: Boolean = false): Boolean {
    val found = PastedLinks(text)
    if (found.magnets.isNotEmpty()) openMagnets(found.magnets, asks)
    when {
      found.links.size == 1 && found.magnets.isEmpty() -> openWeb(found.links[0])
      found.links.isNotEmpty() && found.magnets.isEmpty() -> downloadMedia(found.links.joinToString("\n"))
    }
    return found.magnets.isNotEmpty() || found.links.isNotEmpty()
  }

  private fun openMagnets(links: List<String>, asks: Boolean = false) {
    if (asks || settings.values.showAddOptions) sheet = SheetContent.Magnet(links.joinToString("\n"))
    else place(null) { place -> addMagnets(links, AddOptions(place, settings.values.startAutomatically)) }
  }

  private fun openWeb(link: String) {
    val isTorrent = link.toUri().path.orEmpty().endsWith(".torrent", true)
    viewModelScope.launch {
      // So that it's seen that something is going on.
      if (!isTorrent) show(Tab.media)
      try {
        when (val answer = withContext(Dispatchers.IO) { Links.fetch(link) }) {
          is Links.Answer.Page -> downloadMedia(link)
          is Links.Answer.Torrent -> {
            if (!isTorrent) show(Tab.transfers)
            if (answer.name == "magnet") openMagnets(listOf(answer.data.decodeToString())) else enqueue(answer.data)
          }
        }
      } catch (e: Exception) {
        // Many sites turn away whoever they don't know. The downloader does know them, and can say what's wrong.
        if (isTorrent) report(R.string.couldnt_download_torrent, e) else downloadMedia(link)
      }
    }
  }

  private suspend fun enqueue(data: ByteArray) {
    val torrent = swirl.call(InspectedTorrent.serializer(), "torrent.inspect", "base64" to Base64.encodeToString(data, Base64.NO_WRAP))
    if (!settings.values.showAddOptions) return place(null) { add(torrent, AddOptions(it, settings.values.startAutomatically)) }
    if (sheet is SheetContent.Torrent) waiting += torrent else sheet = SheetContent.Torrent(torrent)
  }

  /** Closes the sheet, and shows the next torrent file if several were opened. */
  fun closeSheet() {
    sheet = waiting.removeFirstOrNull()?.let { SheetContent.Torrent(it) }
  }

  /**
   * Decides where a download goes: the place picked for it, the usual one, or a folder that's asked for now
   * when the person wants that. Nothing happens if they don't pick one.
   */
  fun place(picked: SaveLocation?, use: (SaveLocation) -> Unit) {
    val usual = settings.downloadLocation
    if (picked != null && picked != usual) return use(picked)
    if (!settings.values.asksWhereToSave || usual is SaveLocation.Cloud) return use(usual)
    folderRequest = { path -> if (path != null) use(SaveLocation.Folder(path)) }
  }

  fun add(torrent: InspectedTorrent, options: AddOptions) {
    viewModelScope.launch {
      try {
        swirl.call(
          "torrent.add", "token" to torrent.token, "save" to options.place.toJson(), "paused" to !options.startNow, "sequential" to options.sequential,
          "priority" to options.priority.raw, "labels" to options.labels, "filePriorities" to options.filePriorities + options.skipped.associateWith { 0 })
        added(1, torrent.name)
      } catch (e: Exception) {
        report(R.string.couldnt_add_torrent, e)
      }
    }
  }

  fun addMagnets(links: List<String>, options: AddOptions) {
    viewModelScope.launch {
      var count = 0
      for (link in links) {
        try {
          swirl.call(
            "torrent.addMagnet", "uri" to link.trim(), "save" to options.place.toJson(), "paused" to !options.startNow, "sequential" to options.sequential,
            "priority" to options.priority.raw, "labels" to options.labels)
          count++
        } catch (e: Exception) {
          report(R.string.couldnt_add_magnet, e)
        }
      }
      if (count > 0) added(count, Links.name(links[0]).takeIf { links.size == 1 })
    }
  }

  fun download(item: FeedItem) = place(null) { swirl.feeds.download(item, it, ::downloadMedia) { felt.tryEmit(Haptic.Success) } }

  private fun added(count: Int, name: String?) {
    felt.tryEmit(Haptic.Success)
    news.tryEmit(if (count == 1 && name != null) context.getString(R.string.added_one, name) else context.resources.getQuantityString(R.plurals.added_many, count, count))
  }

  private fun report(title: Int, error: Exception, name: String? = null) {
    swirl.stores.report(Problem(null, error.localizedMessage ?: error.toString(), (error as? EngineException)?.title ?: context.getString(title, name)))
  }

  // Files

  /** Where a transfer's files are: the folder or file itself, or null if nothing is there yet. */
  suspend fun content(id: String): File? {
    val details = runCatching { transfers.details(id) }.getOrNull() ?: return null
    val path = details.contentUrl?.let { if (it.startsWith("file:")) it.toUri().path else it } ?: return File(details.snapshot.savePath)
    return File(path)
  }

  /** Shows the files in the phone's Files app, or in the cloud if that's where they are. */
  fun reveal(id: String) {
    val torrent = transfers.find(id) ?: return
    torrent.cloud?.let { return show(it) }
    viewModelScope.launch {
      val file = content(id) ?: File(torrent.savePath)
      reveal(file)
    }
  }

  /** Finds one file of a transfer and does something with it, if it's on this device. */
  fun findFile(id: String, path: List<String>, use: (File) -> Unit) {
    viewModelScope.launch {
      val whole = content(id) ?: return@launch
      val found = listOf(File(whole, path.joinToString("/")), whole, File(whole.parentFile, path.joinToString("/"))).firstOrNull { it.isFile }
      if (found != null) use(found) else reveal(id)
    }
  }

  fun show(place: CloudLocation) = show(Tab.cloud, "cloud/${place.account}/${place.path}")

  fun share(id: String) {
    viewModelScope.launch {
      val file = content(id)
      val files = if (file == null || !file.exists()) emptyList() else withContext(Dispatchers.IO) { if (file.isDirectory) file.walk().filter { it.isFile }.take(100).toList() else listOf(file) }
      if (files.isEmpty()) shareMagnets(setOf(id)) else Folders.share(context, files)
    }
  }

  private fun magnets(ids: Set<String>) = transfers.state.value.torrents.filter { it.id in ids }.joinToString("\n") { it.magnetURI }
  fun shareMagnets(ids: Set<String>) { Folders.shareText(context, magnets(ids)) }
  fun copyMagnets(ids: Set<String>) = copy(magnets(ids))

  fun copy(text: String) {
    Links.copy(context, text)
    felt.tryEmit(Haptic.Success)
    // From version 13 Android says so itself.
    if (android.os.Build.VERSION.SDK_INT < 33) news.tryEmit(context.getString(R.string.copied))
  }

  /** Shows the folder a file is in. */
  fun reveal(path: File) = Folders.show(context, if (path.isDirectory) path else path.parentFile ?: path)

  fun reveal(item: MediaItem) {
    val cloud = item.cloud
    if (cloud != null) show(if (item.state == MediaItem.State.finished) cloud.copy(path = cloud.path.substringBeforeLast('/', "")) else cloud)
    else reveal(File(item.file ?: item.folder))
  }
}

/** What notifications, widgets, tiles and shortcuts ask the app to show. */
object Actions {
  const val SHOW_TRANSFER = "app.bitrig.swirl.SHOW_TRANSFER"
  const val SHOW_MEDIA = "app.bitrig.swirl.SHOW_MEDIA"
  const val PASTE = "app.bitrig.swirl.PASTE"
  const val ADD_MAGNET = "app.bitrig.swirl.ADD_MAGNET"
  const val ADD_MEDIA = "app.bitrig.swirl.ADD_MEDIA"
  const val ID = "id"
}
