package app.bitrig.swirl.system

import android.content.Context
import app.bitrig.swirl.engine.EngineClient
import kotlinx.serialization.Serializable

/** The terms and the privacy policy, from App/Resources/Legal. The iPhone and the Mac read the same files, so all of them say the same. */
@Serializable
data class Legal(val updated: String, val terms: Document, val privacy: Document) {
  @Serializable
  data class Document(val title: String, val intro: String, val sections: List<Section>)

  /** @property body Paragraphs, and points that begin with a dash. */
  @Serializable
  data class Section(val title: String, val body: List<String>)

  companion object {
    fun read(context: Context): Legal =
      EngineClient.json.decodeFromString(serializer(), context.assets.open("Legal-${Languages.current(context)}.json").bufferedReader().use { it.readText() })
  }
}
