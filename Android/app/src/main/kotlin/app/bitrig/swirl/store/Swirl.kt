package app.bitrig.swirl.store

import android.app.Application
import android.content.Context
import app.bitrig.swirl.BuildConfig
import app.bitrig.swirl.R
import app.bitrig.swirl.engine.*
import app.bitrig.swirl.engine.demo.DemoEngine
import app.bitrig.swirl.player.Playing
import app.bitrig.swirl.system.attempt
import app.bitrig.swirl.system.trace
import app.swirl.bridge.ScriptRunner
import app.swirl.bridge.SwirlNative
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.DeserializationStrategy
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonObject
import java.io.File

/** Something that ended, one way or the other. */
@Serializable
data class Ending(val id: String, val name: String = "", val message: String? = null, val media: MediaItem? = null, val isMedia: Boolean = media != null)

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

  private val client = EngineClient(lazy {
    when {
      wantsDemo -> DemoEngine(demoIsEmpty)
      SwirlNative.isAvailable -> NativeEngine
      // While developing, the interface also runs without the engine. Everyone else has to know that nothing is being transferred.
      BuildConfig.DEBUG -> DemoEngine(demoIsEmpty)
      else -> MissingEngine(context.getString(R.string.engine_missing))
    }
  }, ::untilItRuns)
  val stores = StoreContext(client, scope)
  val settings = SettingsStore(stores, prefs)
  val transfers = TransferStore(stores)
  val media = MediaStore(stores)
  val cloud = CloudStore(stores)
  val feeds = FeedStore(stores)

  /** What the player has, if anything. */
  val playing = MutableStateFlow<Playing?>(null)

  private val done = MutableSharedFlow<Ending>(extraBufferCapacity = 16)
  private val broken = MutableSharedFlow<Ending>(extraBufferCapacity = 16)
  val completed: SharedFlow<Ending> = done
  val failed: SharedFlow<Ending> = broken

  /** How many times picked files are being copied for an upload. */
  val preparing = MutableStateFlow(0)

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
          }
        }
      }
    }
  }

  private suspend fun start() {
    withContext(Dispatchers.IO) {
      if (!client.engine.isDemo) ScriptRunner.start(context)
      client.engine.start(EngineOptions.make(context).toString(), ::receive)
    }
    running.value = true
    attempt { settings.apply(client.call("settings.get") as JsonObject) }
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
        // What was picked is copied there first, and isn't needed once it has arrived. The next ones may be on their way already.
        if (it.items.isEmpty() && preparing.value == 0) scope.launch(Dispatchers.IO) { File(context.cacheDir, "uploads").deleteRecursively() }
      }
      "cloud" -> read(CloudState.serializer(), cloud::apply)
      "feeds" -> read(FeedState.serializer(), feeds::apply)
      "settings" -> read(JsonObject.serializer(), settings::apply)
      "completed" -> read(Ending.serializer()) { done.tryEmit(it) }
      "failed" -> read(Ending.serializer()) { broken.tryEmit(it) }
      "mediaCompleted" -> read(MediaItem.serializer()) { done.tryEmit(Ending(it.id, it.title, media = it)) }
      "mediaFailed" -> read(Ending.serializer()) { broken.tryEmit(it.copy(isMedia = true)) }
      "problem" -> read(EngineProblem.serializer()) { stores.report(Problem(null, it.message, it.title)) }
      "creating" -> read(Creating.serializer()) { creating.value = it.progress.toFloat() }
      "reveal" -> read(Creating.serializer()) { shown.tryEmit(it.path) }
    }
  }

  companion object {
    /** Set before anything else is made, by a test's launch extra. */
    var wantsDemo = false
    /** Without any sample transfers, for what an empty app looks like. */
    var demoIsEmpty = false
    /** Samples for pictures in the stores: nothing has failed, and no service is named. */
    var demoIsForStores = false

    @Volatile
    private var shared: Swirl? = null

    fun get(context: Context): Swirl = shared ?: synchronized(this) {
      shared ?: Swirl(context.applicationContext as Application).also { shared = it }
    }
  }
}
