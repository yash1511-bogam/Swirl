package app.bitrig.swirl

import android.content.Intent
import android.util.Log
import app.bitrig.swirl.engine.EngineClient
import app.bitrig.swirl.engine.EngineException
import app.bitrig.swirl.store.Swirl
import app.bitrig.swirl.store.Tab
import app.bitrig.swirl.ui.AppModel
import app.bitrig.swirl.ui.Filter
import app.bitrig.swirl.ui.SheetContent
import kotlinx.coroutines.launch
import kotlinx.serialization.json.JsonObject

/**
 * Opens any screen with sample transfers, for tests and pictures of debug builds:
 *
 *     adb shell am start -n app.bitrig.swirl/.MainActivity --ez demo true --es tab media --es page transfer/0 --es sheet overview
 */
object Demo {
  /** Has to come before anything else asks for the engine. */
  fun prepare(intent: Intent) {
    if (intent.getBooleanExtra("demo", false)) Swirl.wantsDemo = true
  }

  fun show(app: AppModel, intent: Intent) {
    val prefs = app.swirl.prefs
    when {
      intent.getBooleanExtra("welcome", false) -> prefs.update { copy(hasSeenFilm = false, hasFinishedSetup = false) }
      intent.getBooleanExtra("setup", false) -> prefs.update { copy(hasSeenFilm = true, hasFinishedSetup = false) }
      intent.getBooleanExtra("demo", false) || intent.getBooleanExtra("ready", false) -> prefs.update { copy(hasSeenFilm = true, hasFinishedSetup = true) }
    }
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
    intent.getStringExtra("call")?.let { call(app, it, intent.getStringExtra("args") ?: "{}") }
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
