package app.bitrig.swirl.store

import android.app.Application
import android.content.Context
import app.bitrig.swirl.BuildConfig
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.*
import app.bitrig.swirl.engine.demo.DemoEngine
import app.bitrig.swirl.engine.remote.OwnState
import app.bitrig.swirl.engine.remote.RemoteControl
import app.bitrig.swirl.player.Playing
import app.bitrig.swirl.service.Afterwards
import app.bitrig.swirl.service.FolderWatch
import app.bitrig.swirl.service.NoticePlaces
import app.bitrig.swirl.system.RouteNetwork
import app.bitrig.swirl.system.attempt
import app.bitrig.swirl.system.trace
import app.swirl.bridge.ScriptRunner
import app.swirl.bridge.ToolSandbox
import app.swirl.bridge.SwirlNative
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.DeserializationStrategy
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.io.File

/**
 * Something that ended, one way or the other.
 * @param server The paired server that's shown, for what it told of, and null for this phone's own: where trying again goes, and
 * whose list its notification goes by.
 */
@Serializable
data class Ending(
  val id: String, val name: String = "", val message: String? = null, val media: MediaItem? = null, val isMedia: Boolean = media != null, val server: String? = null,
)

@Serializable
private data class EngineProblem(val title: String? = null, val message: String = "")

@Serializable
private data class Creating(val path: String = "", val progress: Double = 0.0)

/** Everything the app is made of, made once for the whole process. */
class Swirl private constructor(private val context: Application) {
  val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
  val prefs = Prefs(context)

  // Running the engine

  private val holders = MutableStateFlow(emptySet<String>())
  private val running = MutableStateFlow(false)
  val isRunning: StateFlow<Boolean> = running

  /** The Swirl servers this phone is paired with, and which one the screens show. */
  val remote = RemoteControl(context, scope)

  private val client = EngineClient(lazy {
    remote.wrap(when {
      wantsDemo -> DemoEngine(demoIsEmpty)
      SwirlNative.isAvailable -> NativeEngine
      // While developing, the interface also runs without the engine. Everyone else has to know that nothing is being transferred.
      BuildConfig.DEBUG -> DemoEngine(demoIsEmpty)
      else -> MissingEngine(context.getString(R.string.engine_missing))
    })
  }, ::untilItRuns)
  val stores = StoreContext(client, scope)
  val settings = SettingsStore(stores, prefs)
  val transfers = TransferStore(stores)
  val media = MediaStore(stores)
  val cloud = CloudStore(stores)
  /** Uploads that were begun at the services and never finished. */
  val unfinished = UnfinishedStore(stores)
  /** Ordinary downloads from the web, the third kind of transfer. */
  val web = WebStore(stores)
  /** Renaming, moving, copying, links, searching and space in the browser, and folders kept in step. */
  val manage = CloudManageStore(stores)
  val feeds = FeedStore(stores)
  val feedRules = FeedRuleStore(stores)
  val categories = CategoryStore(stores)
  /** Time plans, conditions, slow transfers, the history and mobile data. */
  val queue = QueueStore(stores, settings, remote)
  /** Backups, automatic copies, moving in from other apps and out, and repairs. */
  val backups = BackupStore(stores, prefs) { restart() }

  /** What the player has, if anything. */
  val playing = MutableStateFlow<Playing?>(null)

  /** What really moves, as the engine sees it, for keeping the processor awake. */
  val work = MutableStateFlow(WorkState())

  private val done = MutableSharedFlow<Ending>(extraBufferCapacity = 16)
  private val broken = MutableSharedFlow<Ending>(extraBufferCapacity = 16)
  val completed: SharedFlow<Ending> = done
  val failed: SharedFlow<Ending> = broken
  private val uploaded = MutableSharedFlow<UploadsFinished>(extraBufferCapacity = 4)
  /** Everything on its way to the cloud arrived, for the notification at the end. */
  val uploadsFinished: SharedFlow<UploadsFinished> = uploaded

  /** How many times picked files are being copied for an upload. */
  val preparing = MutableStateFlow(0)

  private val ownUploadList = OwnState(UploadList.serializer())
  private val ownWebState = OwnState(WebState.serializer())

  /**
   * This phone's own uploads, also while the screens show a server's, which go on there: what its uploads job and the copies of
   * picked files go by. Null until its engine said what it has.
   */
  fun ownUploads(): UploadList? = ownUploadList.read(remote.localState("uploads"))

  /** This phone's own web downloads in the same way, for its web downloads job. */
  fun ownWeb(): WebState? = ownWebState.read(remote.localState("web"))

  /**
   * This phone's own settings, also while the screens show a server's: what its own services go by, such as the folders it watches and
   * the conditions its jobs wait for. Until its engine has said, the settings that were last shown stand in.
   */
  fun ownSettings(): EngineSettings = if (remote.chosen.value == null) settings.values else remote.ownSettingsNow()?.let(::EngineSettings) ?: settings.values

  /** The same as it changes, for this phone's own services. */
  val ownSettingsState: Flow<EngineSettings> =
    combine(remote.chosen, settings.state, remote.ownSettings) { chosen, shown, own -> if (chosen == null) shown else own?.let(::EngineSettings) ?: shown }

  /** How far a new torrent's content has been read. */
  val creating = MutableStateFlow(0f)
  private val shown = MutableSharedFlow<String>(extraBufferCapacity = 4)
  /** Files the engine wants to point out, such as a torrent it has just made. */
  val reveals: SharedFlow<String> = shown

  init {
    scope.launch {
      holders.collectLatest { reasons ->
        if (reasons.isNotEmpty() && !running.value) {
          // Once begun, neither of these may end halfway because somebody else asks for the engine.
          withContext(NonCancellable) { start() }
        } else if (reasons.isEmpty() && running.value) {
          // Someone who comes right back finds everything as it was.
          delay(8_000)
          withContext(NonCancellable) {
            withContext(Dispatchers.IO) { client.engine.stop() }
            running.value = false
            // A stopped engine moves nothing.
            work.value = WorkState()
          }
        }
      }
    }
  }

  private suspend fun start() {
    withContext(Dispatchers.IO) {
      if (!client.engine.isDemo) ScriptRunner.start(context)
      if (!client.engine.isDemo) ToolSandbox.start(context)
      client.engine.start(EngineOptions.make(context).toString(), ::receive)
    }
    running.value = true
    // The engine binds its sockets to the networks Kotlin reports, so they go to it from the start.
    RouteNetwork.attach(context, this)
    attempt { settings.apply(client.call("settings.get") as JsonObject) }
    moveConditions()
    // Every backup has the person's own choices of this app, the automatic ones too.
    backups.handIn(prefs.values)
  }

  /** Stops the engine and starts it again, which puts in place what a restore brought for the settings and the feeds. */
  private suspend fun restart() = withContext(NonCancellable) {
    if (!running.value) return@withContext
    withContext(Dispatchers.IO) { client.engine.stop() }
    running.value = false
    work.value = WorkState()
    start()
  }

  /**
   * Before the engine decided, "only Wi-Fi" and "pause on low battery" were the phone's own settings, and transfers that waited for
   * them were paused and remembered. Once, the settings become the engine's conditions and what was paused goes on, since the
   * engine holds it back by itself while it has to. Only with the engine's own settings at hand, so that nothing else is replaced.
   */
  private fun moveConditions() {
    val old = prefs.values
    if (old.movedConditions || !ownSettings().values.containsKey("queue")) return
    // Only once this phone's own are known, also while a server is shown: until then, it waits for the next start.
    if (remote.chosen.value != null && remote.ownSettingsNow() == null) return
    if (old.onlyWifi || old.pausesOnLowBattery) {
      // They were this phone's, so they go to its own engine, also while a server is shown.
      queue.changeHere {
        copy(
          conditions = conditions.copy(
            mobileData = if (old.onlyWifi) MobileDataRule(MobileDataRule.Kind.never) else conditions.mobileData,
            minimumBattery = if (old.pausesOnLowBattery) QueueStore.LOW_BATTERY else conditions.minimumBattery,
          ),
        )
      }
    }
    // What was paused here is this phone's own, also while a server is shown, so it goes on in this phone's engine.
    val held = old.held
    val heldMedia = old.heldMedia
    if (held.isNotEmpty() || heldMedia.isNotEmpty()) scope.launch(Dispatchers.IO) {
      if (held.isNotEmpty()) remote.callHere("torrent.resume", JsonObject(mapOf("ids" to JsonArray(held.map { JsonPrimitive(it) }))).toString())
      for (id in heldMedia) remote.callHere("media.resume", JsonObject(mapOf("id" to JsonPrimitive(id))).toString())
    }
    prefs.update { copy(movedConditions = true, held = emptySet(), heldMedia = emptySet()) }
  }

  /** Waits while it's starting, which takes seconds after an update. If nobody holds it, somebody may be just about to. */
  private suspend fun untilItRuns() {
    if (!running.value) withTimeoutOrNull(if (holders.value.isEmpty()) 3_000 else 30_000) { running.first { it } }
  }

  /** Downloads that finished since the app was last open. Asking forgets them. */
  fun finishedWhileAway(): Int = prefs.values.finishedWhileAway.also { prefs.update { copy(finishedWhileAway = 0) } }

  /** Keeps the engine running for as long as something needs it. */
  fun hold(reason: String) = holders.update { it + reason }
  fun release(reason: String) = holders.update { it - reason }

  /** Runs something that needs the engine, starting it if it has to, such as for a widget's button. */
  suspend fun <T> withEngine(reason: String, work: suspend Swirl.() -> T): T {
    hold(reason)
    try {
      withTimeoutOrNull(20_000) { running.first { it } }
      return work()
    } finally {
      release(reason)
    }
  }

  suspend fun call(method: String, vararg arguments: Pair<String, Any?>) = client.call(method, *arguments)
  suspend fun <T> call(answer: DeserializationStrategy<T>, method: String, vararg arguments: Pair<String, Any?>) = client.call(answer, method, *arguments)

  /**
   * The same of this phone's own engine, whatever the screens show: for what needs files of this phone, which a server doesn't have. Throws
   * what the engine said.
   */
  suspend fun callHere(method: String, vararg arguments: Pair<String, Any?>): JsonElement = withContext(Dispatchers.IO) {
    untilItRuns()
    val answer = checkNotNull(remote.callHere(method, EngineClient.json(*arguments).toString())) { method }
    remote.failure(answer)?.let { throw it }
    (EngineClient.json.parseToJsonElement(answer) as? JsonObject)?.get("ok") ?: JsonNull
  }
  suspend fun <T> callHere(answer: DeserializationStrategy<T>, method: String, vararg arguments: Pair<String, Any?>): T =
    EngineClient.json.decodeFromJsonElement(answer, callHere(method, *arguments))

  /** Tells the engine that Android wants memory back, so that it keeps less on its way. Only an engine that runs has any. */
  fun memoryPressure(level: String) {
    if (!running.value) return
    scope.launch { attempt { client.call("app.memoryPressure", "level" to level) } }
  }

  /**
   * Tells the engine that the app is on screen again. Android doesn't warn an app on screen since version 14, so the engine
   * reads what's left by itself, and at once now. One that isn't running reads it when it starts.
   */
  fun cameToFront() {
    if (!running.value) return
    scope.launch { attempt { client.call("app.cameToFront") } }
  }

  /** Called on the engine's thread. */
  private fun receive(name: String, text: String) {
    trace("SwirlEvent") { "$name ${text.length}" }
    fun <T> read(type: DeserializationStrategy<T>, use: (T) -> Unit) {
      val value = runCatching { EngineClient.json.decodeFromString(type, text) }.onFailure { trace { "Couldn't read $name: ${it::class.simpleName}" } }.getOrNull() ?: return
      scope.launch(Dispatchers.Main) { use(value) }
    }
    when (name) {
      "update" -> read(SessionUpdate.serializer(), transfers::apply)
      "media" -> read(MediaList.serializer(), media::apply)
      "uploads" -> read(UploadList.serializer()) {
        cloud.apply(it)
        // What was picked is copied there first, and isn't needed once it has arrived. The next ones may be on their way already. Only
        // this phone's own list says so: a server that's shown has its own, which says nothing about these copies.
        scope.launch(Dispatchers.IO) { if (copiesAreDone(ownUploads(), preparing.value)) File(context.cacheDir, "uploads").deleteRecursively() }
      }
      "cloud" -> read(CloudState.serializer(), cloud::apply)
      "unfinished" -> read(UnfinishedState.serializer(), unfinished::apply)
      "sync" -> read(SyncState.serializer(), manage::apply)
      "feeds" -> read(FeedState.serializer(), feeds::apply)
      "feedRules" -> read(FeedRuleState.serializer(), feedRules::apply)
      "settings" -> read(JsonObject.serializer(), settings::apply)
      "completed" -> read(Ending.serializer()) { done.tryEmit(it) }
      "failed" -> read(Ending.serializer()) { broken.tryEmit(it) }
      "mediaCompleted" -> read(MediaItem.serializer()) { done.tryEmit(Ending(it.id, it.title, media = it, server = NoticePlaces.server(text))) }
      "mediaFailed" -> read(Ending.serializer()) { broken.tryEmit(it.copy(isMedia = true)) }
      "uploadsFinished" -> read(UploadsFinished.serializer()) { uploaded.tryEmit(it) }
      // Web downloads are told of the way video and audio are, and open where both are.
      "web" -> read(WebState.serializer(), web::apply)
      "webCompleted" -> read(WebDownload.serializer()) { done.tryEmit(Ending(it.id, it.name, isMedia = true, server = NoticePlaces.server(text))) }
      "webFailed" -> read(Ending.serializer()) { broken.tryEmit(it.copy(isMedia = true)) }
      "webNotify" -> read(AfterwardsNotice.serializer()) { Afterwards.notify(context, it) }
      "webAutomation" -> read(AfterwardsNotice.serializer()) { Afterwards.broadcast(context, it) }
      "problem" -> read(EngineProblem.serializer()) { stores.report(Problem(null, it.message, it.title)) }
      "creating" -> read(Creating.serializer()) { creating.value = it.progress.toFloat() }
      "reveal" -> read(Creating.serializer()) { shown.tryEmit(it.path) }
      "work" -> read(WorkState.serializer()) { work.value = it }
      "categories" -> read(CategoriesState.serializer(), categories::apply)
      "category.notify" -> read(AfterwardsNotice.serializer()) { Afterwards.notify(context, it) }
      "category.automation" -> read(AfterwardsNotice.serializer()) { Afterwards.broadcast(context, it) }
      "route" -> read(RouteState.serializer()) { RouteNetwork.apply(context, it) }
      "backups" -> read(BackupState.serializer(), backups::apply)
      "watchedFolders", "watch.notify" -> FolderWatch.receive(context, name, text)
      "ssh.questions", "ssh.sign" -> SecureShellEvents.receive(this, name, text)
    }
  }

  companion object {
    /** Set before anything else is made, by a test's launch extra. */
    var wantsDemo = false
    /** Without any sample transfers, for what an empty app looks like. */
    var demoIsEmpty = false
    /** Samples for pictures in the stores: nothing has failed, and no service is named. */
    var demoIsForStores = false

    /** Whether the copies of picked files can go: once nothing of this phone's own is on its way, and nothing is being copied. */
    internal fun copiesAreDone(own: UploadList?, preparing: Int) = own != null && own.items.isEmpty() && preparing == 0

    @Volatile
    private var shared: Swirl? = null

    fun get(context: Context): Swirl = shared ?: synchronized(this) {
      shared ?: Swirl(context.applicationContext as Application).also { shared = it }
    }
  }
}
