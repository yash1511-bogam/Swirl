package app.bitrig.swirl.engine.remote

import app.bitrig.swirl.engine.EngineClient
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

/**
 * A server's web downloads on this phone. A page whose files wait to be chosen is the server's own screen's there, so servers don't
 * take its offer from afar: the page is read there (`web.pageLinks`), the offer is kept here and shown in the server's `web` state in place of
 * the server's own, and its files are added there by kind (`web.addPage`). An address typed on this phone only goes as typed with the right to
 * manage there, since only then may the server visit its own network for this phone.
 */
internal class RemoteWebOffer {
  /** The offered page as the `web` event has it, {page, links, kinds}. */
  @Volatile private var offer: JsonObject? = null
  /** What the add sheet chose for the page's files. */
  @Volatile private var options: Map<String, JsonElement> = emptyMap()

  fun handles(method: String) = method in OFFERS

  /** Forgets the offer, such as when another place is shown. */
  fun forget() {
    offer = null
    options = emptyMap()
  }

  /**
   * `web.offerPage`, `web.takeOffer` and `web.dismissOffer`, answered as the bridge answers them. `deliver` gets the `web` state again, and
   * `invalid` says in the person's words which argument was missing.
   */
  fun call(remote: RemoteEngine, method: String, arguments: String, invalid: (String) -> String, deliver: (String) -> Unit): String {
    val given = parsed(arguments) ?: JsonObject(emptyMap())
    return when (method) {
      "web.offerPage" -> {
        val url = (given["url"] as? JsonPrimitive)?.takeIf { it.isString }?.content ?: return failure("url", invalid)
        val read = buildMap<String, JsonElement> {
          put("url", JsonPrimitive(url))
          for (key in SIGN_IN + "typed") given[key]?.let { put(key, it) }
        }
        val answer = remote.call("web.pageLinks", untyped(remote, "web.pageLinks", JsonObject(read)).toString())
        val page = okValue(answer) as? JsonObject ?: return answer
        val links = page["links"] as? JsonArray
        if (links.isNullOrEmpty()) return ok("{\"offered\":false}")
        offer = JsonObject(mapOf("page" to JsonPrimitive(url), "links" to links, "kinds" to (page["kinds"] as? JsonArray ?: JsonArray(emptyList()))))
        options = given.filterKeys { it != "url" }
        deliver(withOffer(remote.state("web")?.toString()))
        ok("{\"offered\":true}")
      }
      "web.takeOffer" -> {
        val kept = offer ?: return ok("{\"ids\":[]}")
        val page = (kept["page"] as? JsonPrimitive)?.content ?: return ok("{\"ids\":[]}")
        val kinds = given["kinds"] as? JsonArray ?: return failure("kinds", invalid)
        val add = JsonObject(options + mapOf("url" to JsonPrimitive(page), "kinds" to kinds))
        val answer = remote.call("web.addPage", untyped(remote, "web.addPage", add).toString())
        // One that the server refused stays offered, to be tried again.
        if (!isError(answer)) {
          forget()
          deliver(withOffer(remote.state("web")?.toString()))
        }
        answer
      }
      else -> {
        forget()
        deliver(withOffer(remote.state("web")?.toString()))
        ok("null")
      }
    }
  }

  /** The server's `web` state, with this phone's offer in place of the server's own. */
  fun withOffer(json: String?): String {
    val state = json?.let { parsed(it) } ?: JsonObject(emptyMap())
    val kept = offer?.let { mapOf("pageOffer" to it) }.orEmpty()
    return JsonObject(state.filterKeys { it != "pageOffer" } + kept).toString()
  }

  companion object {
    private val OFFERS = setOf("web.offerPage", "web.takeOffer", "web.dismissOffer")
    private val SIGN_IN = listOf("user", "password", "cookies", "headers")

    /** The arguments for the server, without `typed` where this phone's rights there don't reach that far. */
    fun untyped(remote: RemoteEngine, method: String, arguments: String): String {
      val given = parsed(arguments) ?: return arguments
      return if ("typed" in given) untyped(remote, method, given).toString() else arguments
    }

    private fun untyped(remote: RemoteEngine, method: String, arguments: JsonObject): JsonObject {
      val needs = RemoteRights.needs(method, arguments) ?: return arguments
      return if (needs > remote.server.rights) JsonObject(arguments - "typed") else arguments
    }

    private fun parsed(text: String) = runCatching { EngineClient.json.parseToJsonElement(text) as? JsonObject }.getOrNull()

    private fun okValue(answer: String): JsonElement? = parsed(answer)?.get("ok")

    private fun isError(answer: String) = parsed(answer)?.containsKey("error") != false

    private fun ok(value: String) = "{\"ok\":$value}"

    private fun failure(name: String, invalid: (String) -> String): String {
      val error = JsonObject(mapOf("code" to JsonPrimitive("invalid"), "message" to JsonPrimitive(invalid(name)), "detail" to JsonPrimitive(name)))
      return JsonObject(mapOf("error" to error)).toString()
    }
  }
}
