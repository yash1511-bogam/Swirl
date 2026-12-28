package app.bitrig.swirl

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.res.Configuration
import android.util.Log
import android.view.ViewGroup
import android.view.inspector.WindowInspector
import androidx.activity.ComponentActivity
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.node.RootForTest
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsNode
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.semantics.getOrNull
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.unit.Dp
import androidx.core.content.ContextCompat
import androidx.core.view.children
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.viewModelScope
import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.engine.EngineException
import app.bitrig.swirl.store.Swirl
import app.bitrig.swirl.store.Tab
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.Filter
import app.bitrig.swirl.ui.SheetContent
import app.bitrig.swirl.ui.theme.Fold
import java.util.Locale
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.serialization.json.JsonObject

/**
 * Opens any screen with sample transfers, for tests and pictures of debug builds:
 *
 *     adb shell am start -n app.bitrig.swirl/.MainActivity --ez demo true --es tab media --es page transfer/0 --es sheet overview
 */
object Demo {
  /**
   * For pictures of foldables that the emulator doesn't have: "flat" and "book" fold from top to bottom, "turned" and "table" from side to side, and "thirds" folds twice.
   * Those that are "book" or "table", or end with it, are half open.
   */
  var fold by mutableStateOf<String?>(null)
    private set

  fun folds(name: String, width: Dp, height: Dp): List<Fold> = when (name) {
    "turned", "table" -> listOf(Fold(false, height / 2, height / 2, name == "table", height))
    "thirds", "thirds-book" -> listOf(width / 3, width * 2 / 3).map { Fold(true, it, it, name == "thirds-book", width) }
    "thirds-turned", "thirds-table" -> listOf(height / 3, height * 2 / 3).map { Fold(false, it, it, name == "thirds-table", height) }
    else -> listOf(Fold(true, width / 2, width / 2, name == "book", width))
  }

  /** Has to come before anything else asks for the engine. */
  fun prepare(intent: Intent) {
    if (intent.getBooleanExtra("demo", false)) Swirl.wantsDemo = true
    if (intent.getBooleanExtra("empty", false)) Swirl.demoIsEmpty = true
    if (intent.getBooleanExtra("store", false)) Swirl.demoIsForStores = true
  }

  fun show(app: AppModel, intent: Intent) {
    val prefs = app.swirl.prefs
    when {
      intent.getBooleanExtra("welcome", false) -> prefs.update { copy(hasSeenFilm = false, hasFinishedSetup = false) }
      intent.getBooleanExtra("setup", false) -> prefs.update { copy(hasSeenFilm = true, hasFinishedSetup = false) }
      intent.getBooleanExtra("demo", false) || intent.getBooleanExtra("ready", false) -> prefs.update { copy(hasSeenFilm = true, hasFinishedSetup = true) }
    }
    intent.getStringExtra("fold")?.let { fold = it.takeIf { it != "none" } }
    intent.getStringExtra("hand")?.let { hand -> prefs.update { copy(isLeftHanded = hand == "left") } }
    if (intent.hasExtra("material")) app.setMaterialYou(intent.getBooleanExtra("material", false))
    intent.getStringExtra("tab")?.let { name -> app.show(Tab.valueOf(name)) }
    intent.getStringExtra("filter")?.let { app.filter = Filter.Kind.valueOf(it) }
    intent.getStringExtra("section")?.toIntOrNull()?.let { app.lastSection = it }
    intent.getStringExtra("page")?.let(app::openSoon)
    when (intent.getStringExtra("sheet")) {
      "magnet" -> app.sheet = SheetContent.Magnet()
      "create" -> app.sheet = SheetContent.Create
      "feed" -> app.sheet = SheetContent.Feed()
      "overview" -> app.sheet = SheetContent.Overview
      "filters" -> app.sheet = SheetContent.Filters
      "sort" -> app.sheet = SheetContent.Sort
      "actions" -> app.transfers.state.value.torrents.firstOrNull()?.let { app.sheet = SheetContent.Actions(setOf(it.id)) }
      "none" -> app.sheet = null
    }
    intent.getStringExtra("media")?.let(app::downloadMedia)
    listOf("tap", "hold", "fill", "find").forEach { action -> intent.getStringExtra(action)?.let { touch(app.localized, it, action, intent.getStringExtra("with")) } }
    intent.getIntExtra("step", 0).let { if (it > 0) announce(app, it, intent.getStringExtra("measure")) }
    intent.getStringExtra("call")?.let { call(app, it, intent.getStringExtra("args") ?: "{}") }
  }

  /**
   * The same steps as a broadcast, which doesn't disturb a finger that's down:
   *
   *     adb shell am broadcast -a app.bitrig.swirl.DEMO -p app.bitrig.swirl --es tap Remove --ei step 7
   */
  fun listen(activity: ComponentActivity, app: AppModel) {
    val receiver = object : BroadcastReceiver() {
      override fun onReceive(context: Context, intent: Intent) = show(app, intent)
    }
    ContextCompat.registerReceiver(activity, receiver, IntentFilter("app.bitrig.swirl.DEMO"), ContextCompat.RECEIVER_EXPORTED)
    activity.lifecycle.addObserver(LifecycleEventObserver { _, event -> if (event == Lifecycle.Event.ON_DESTROY) activity.unregisterReceiver(receiver) })
  }

  /** Every node of every window of the app, the topmost first. */
  private fun nodes(): List<SemanticsNode> {
    val roots = WindowInspector.getGlobalWindowViews().asReversed().flatMap { window ->
      generateSequence(listOf(window)) { views -> views.flatMap { (it as? ViewGroup)?.children?.toList().orEmpty() }.ifEmpty { null } }.flatten().filterIsInstance<RootForTest>()
    }
    fun all(node: SemanticsNode): Sequence<SemanticsNode> = sequenceOf(node) + node.children.asSequence().flatMap(::all)
    return roots.flatMap { all(it.semanticsOwner.unmergedRootSemanticsNode) }
  }

  /**
   * Says in the log that a step is done, once nothing has moved for a while.
   * @param measured Writes where everything is that can be touched, in dp, under this name.
   */
  private fun announce(app: AppModel, step: Int, measured: String?) {
    app.viewModelScope.launch {
      var before = emptyList<Any>()
      var still = 0
      delay(150)
      while (still < 4) {
        val now = nodes().map { it.id to it.boundsInWindow }
        val isLoaded = app.transfers.state.value.hasLoaded || !app.swirl.prefs.values.hasFinishedSetup
        still = if (isLoaded && now.isNotEmpty() && now == before) still + 1 else 0
        before = now
        delay(70)
      }
      if (measured != null) measure(app.localized, measured)
      Log.i("SwirlReady", "step $step")
    }
  }

  private fun measure(context: Context, name: String) {
    val density = context.resources.displayMetrics.density
    val nodes = nodes()
    fun words(node: SemanticsNode): List<String> = listOfNotNull(
      node.config.getOrNull(SemanticsProperties.TestTag), node.config.getOrNull(SemanticsProperties.ContentDescription)?.joinToString(), node.config.getOrNull(SemanticsProperties.Text)?.joinToString { it.text })
    fun all(node: SemanticsNode): List<String> = words(node) + node.children.flatMap(::all)
    Log.i("SwirlSize", "$name|window|0|0|${nodes.maxOf { it.boundsInWindow.right } / density}|${nodes.maxOf { it.boundsInWindow.bottom } / density}")
    nodes.filter { SemanticsActions.OnClick in it.config || SemanticsActions.SetText in it.config || SemanticsProperties.TestTag in it.config || SemanticsProperties.Heading in it.config }.forEach { node ->
      val place = node.boundsInWindow
      if (!place.isEmpty) Log.i("SwirlSize", "$name|${all(node).firstOrNull().orEmpty().take(40)}|${place.left / density}|${place.top / density}|${place.right / density}|${place.bottom / density}")
    }
  }

  private fun translated(context: Context, text: String): String {
    val english = context.createConfigurationContext(Configuration(context.resources.configuration).apply { setLocale(Locale.ENGLISH) })
    return R.string::class.java.fields.map { it.getInt(null) }.firstOrNull { english.getString(it) == text }?.let(context::getString) ?: text
  }

  /**
   * Presses, holds or fills in what has this text or description, in whichever window is on top:
   * --es tap Remove, --es tap "More#2" for the second one, --es hold "Debian 13 netinst", --es fill Name --es with Films.
   * --es find Remove writes where it is to the log.
   */
  private fun touch(context: Context, text: String, action: String, value: String?) {
    fun words(node: SemanticsNode) = listOfNotNull(
      node.config.getOrNull(SemanticsProperties.Text)?.joinToString { it.text }, node.config.getOrNull(SemanticsProperties.ContentDescription)?.joinToString())
    val nodes = nodes()
    // The same steps work in every language: the English words lead to the translated ones.
    val number = text.substringAfter("#", "").toIntOrNull()?.minus(1) ?: 0
    val here = translated(context, text.substringBefore("#"))
    val exact = nodes.filter { here in words(it) }
    val found = exact.getOrNull(number) ?: nodes.firstOrNull { node -> words(node).any { here in it } }
    if (action == "find") return Log.i("SwirlAt", found?.boundsInWindow?.center?.let { "${it.x.toInt()} ${it.y.toInt()}" } ?: "0 0").let {}
    // What can be pressed is often around the words.
    val done = generateSequence(found) { it.parent }.any { node ->
      when (action) {
        "fill" -> node.config.getOrNull(SemanticsActions.SetText)?.action?.invoke(AnnotatedString(value.orEmpty()))
        "hold" -> node.config.getOrNull(SemanticsActions.OnLongClick)?.action?.invoke()
        else -> node.config.getOrNull(SemanticsActions.OnClick)?.action?.invoke()
      } == true
    }
    if (!done) Log.w("SwirlCall", "Nothing to $action: $text")
  }

  /** Asks the engine for something and writes its answer to the log: --es call torrent.pauseAll */
  private fun call(app: AppModel, method: String, arguments: String) {
    app.swirl.scope.launch {
      val answer = runCatching {
        val values = EngineClient.json.parseToJsonElement(arguments) as JsonObject
        app.swirl.withEngine("test") { call(method, *values.map { it.key to it.value }.toTypedArray()) }.toString()
      }.getOrElse { "failed: ${(it as? EngineException)?.code} ${it.message}" }
      answer.chunked(3_500).forEach { Log.i("SwirlCall", "$method $it") }
    }
  }
}
