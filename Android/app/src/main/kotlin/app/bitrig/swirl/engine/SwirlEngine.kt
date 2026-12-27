package app.bitrig.swirl.engine

import app.swirl.bridge.SwirlNative
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonObject

/** What runs the transfers. Docs/MOBILE.md describes the methods and events. */
interface SwirlEngine {
  /** Whether this only pretends, with sample data. */
  val isDemo: Boolean

  fun start(options: String, onEvent: (name: String, json: String) -> Unit)

  /** Waits for the answer, which is {"ok":…} or {"error":{…}}. */
  fun call(method: String, arguments: String): String
  fun stop()
}

/** The Swift engine, the same one the Mac app has. */
object NativeEngine : SwirlEngine {
  override val isDemo = false

  override fun start(options: String, onEvent: (String, String) -> Unit) =
    SwirlNative.start(options) { name, json -> onEvent(name, json) }

  override fun call(method: String, arguments: String) = SwirlNative.call(method, arguments)
  override fun stop() = SwirlNative.stop()
}

/** Stands in for an engine that can't be loaded, and says so instead of showing anything that isn't there. */
class MissingEngine(private val explanation: String) : SwirlEngine {
  override val isDemo = false

  override fun start(options: String, onEvent: (String, String) -> Unit) =
    onEvent("problem", buildJsonObject { put("message", explanation) }.toString())

  override fun call(method: String, arguments: String) =
    buildJsonObject { putJsonObject("error") { put("message", explanation) } }.toString()

  override fun stop() = Unit
}
