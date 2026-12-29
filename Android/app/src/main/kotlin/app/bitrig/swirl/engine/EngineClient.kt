package app.bitrig.swirl.engine

import app.bitrig.swirl.system.trace
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.DeserializationStrategy
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonObject

/** A problem the engine explains in the person's language. */
class EngineException(val title: String?, message: String, val code: String?, val detail: String? = null) : Exception(message)

/**
 * Speaks JSON with the engine, so nothing else has to.
 * @param ready Waits until it can answer. What another app shares can be there before the engine is.
 */
class EngineClient(engine: Lazy<SwirlEngine>, private val ready: suspend () -> Unit = {}) {
  /** Loading the real one takes a moment, so only ask for it on another thread. */
  val engine by engine

  suspend fun call(method: String, vararg arguments: Pair<String, Any?>): JsonElement = withContext(Dispatchers.IO) {
    ready()
    val answer = json.parseToJsonElement(engine.call(method, json(*arguments).toString())).jsonObject
    answer["error"]?.let { error ->
      val problem = error as? JsonObject
      fun text(key: String) = (problem?.get(key) as? JsonPrimitive)?.contentOrNull
      trace { "$method: ${text("code")}" }
      throw EngineException(text("title"), text("message") ?: method, text("code"), text("detail"))
    }
    answer["ok"] ?: JsonNull
  }

  suspend fun <T> call(answer: DeserializationStrategy<T>, method: String, vararg arguments: Pair<String, Any?>): T {
    val element = call(method, *arguments)
    return withContext(Dispatchers.Default) { json.decodeFromJsonElement(answer, element) }
  }

  companion object {
    /** Forgiving, so an engine that's a little newer or older than the app still works with it. */
    val json = Json {
      ignoreUnknownKeys = true
      coerceInputValues = true
      explicitNulls = false
      encodeDefaults = true
    }

    /** Missing values are left out, as the engine does. */
    fun json(vararg values: Pair<String, Any?>) =
      JsonObject(values.mapNotNull { (key, value) -> value?.let { key to element(it) } }.toMap())

    private fun element(value: Any): JsonElement = when (value) {
      is JsonElement -> value
      is Boolean -> JsonPrimitive(value)
      is Number -> JsonPrimitive(value)
      is Collection<*> -> JsonArray(value.map { element(it ?: JsonNull) })
      is Map<*, *> -> JsonObject(value.entries.associate { (key, item) -> key.toString() to element(item ?: JsonNull) })
      else -> JsonPrimitive(value.toString())
    }
  }
}
