package app.bitrig.swirl.engine.demo

import app.bitrig.swirl.engine.*
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonPrimitive

/**
 * The `unfinished.` methods of the sample engine, for debug builds, as Engine+Unfinished.swift answers them. The sample connection's service
 * keeps one upload Swirl began and one of another app, until they're removed. Nothing is sent anywhere.
 */
internal class DemoUnfinished(private val send: (String, String) -> Unit, private val accounts: () -> List<CloudAccount>) {
  private val json = EngineClient.json
  private var looks = mapOf<String, UnfinishedLook>()
  private var reviewing: String? = null

  private fun samples() = listOf(
    UnfinishedUpload("demo-1", "s3", "Films/Big Buck Bunny.mkv", "Big Buck Bunny.mkv", DemoData.now() - 3 * 86_400, 1_610_612_736, isSwirls = true),
    UnfinishedUpload("demo-2", "s3", "Backups/photos-2025.tar", "photos-2025.tar", DemoData.now() - 40 * 86_400, 734_003_200),
  )

  /** Every connection whose service keeps unfinished uploads, which are those that take files in parts. */
  private fun state() = UnfinishedState(
    accounts().filter { it.provider !in setOf(CloudProvider.sftp, CloudProvider.ftp) }.associate { it.id to (looks[it.id] ?: UnfinishedLook()) },
    reviewing,
  )

  private fun asked(account: String) = UnfinishedLook(looks[account]?.takeIf { it.isAsked }?.uploads ?: samples(), isAsked = true, isComplete = true)

  fun sendState() = send("unfinished", json.encodeToString(UnfinishedState.serializer(), state()))

  private fun JsonObject.text(key: String) = this[key]?.jsonPrimitive?.contentOrNull.orEmpty()

  fun answer(method: String, args: JsonObject): JsonElement {
    val account = args.text("id")
    when (method) {
      "unfinished.remember" -> if (looks[account] == null) looks = looks + (account to UnfinishedLook(samples().filter { it.isSwirls }))
      // What was removed stays removed.
      "unfinished.look" -> looks = looks + (account to asked(account))
      "unfinished.review" -> {
        reviewing = account
        looks = looks + (account to asked(account))
      }
      "unfinished.close" -> reviewing = null
      "unfinished.remove" -> looks[account]?.let { look -> looks = looks + (account to look.copy(uploads = look.uploads.filter { it.id != args.text("upload") })) }
      "unfinished.removeSwirls" -> looks[account]?.let { look -> looks = looks + (account to look.copy(uploads = look.uploads.filter { !it.isSwirls })) }
      else -> throw EngineException(null, "Unknown method $method", "unknownMethod")
    }
    sendState()
    return JsonNull
  }
}
