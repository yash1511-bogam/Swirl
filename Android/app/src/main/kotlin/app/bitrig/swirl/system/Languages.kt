package app.bitrig.swirl.system

import android.app.LocaleManager
import android.content.Context
import android.content.res.Configuration
import android.os.Build
import android.os.LocaleList
import app.bitrig.swirl.R
import app.bitrig.swirl.store.Prefs
import java.util.Locale

/** The app's own language, apart from the phone's. Android keeps it from version 13; before that Swirl does. */
object Languages {
  val all = listOf("en", "de", "es", "fr", "hi", "it", "ja", "ko", "pt-BR", "ru", "zh-Hans")

  /** The one that's shown, as a name from `all`. */
  fun current(context: Context): String = context.getString(R.string.language_code)

  fun name(tag: String): String = Locale.forLanguageTag(tag).let { it.getDisplayName(it).replaceFirstChar { c -> c.titlecase(it) } }

  /** What was chosen for Swirl, or null to follow the phone. */
  fun chosen(context: Context): String? {
    val tag = if (Build.VERSION.SDK_INT >= 33) {
      context.getSystemService(LocaleManager::class.java).applicationLocales.takeIf { !it.isEmpty }?.get(0)?.toLanguageTag()
    } else {
      Prefs(context).values.language.ifEmpty { null }
    } ?: return null
    return all.firstOrNull { it.equals(tag, true) } ?: all.firstOrNull { it.substringBefore('-') == tag.substringBefore('-') }
  }

  /** @return Whether the screen has to be made again for it, which Android does by itself from version 13. */
  fun choose(context: Context, prefs: Prefs, tag: String?): Boolean {
    if (Build.VERSION.SDK_INT >= 33) {
      context.getSystemService(LocaleManager::class.java).applicationLocales = if (tag == null) LocaleList.getEmptyLocaleList() else LocaleList.forLanguageTags(tag)
      return false
    }
    prefs.update { copy(language = tag.orEmpty()) }
    return true
  }

  /** The same context in the chosen language, for Android 12 and before. */
  fun wrap(context: Context): Context {
    if (Build.VERSION.SDK_INT >= 33) return context
    val tag = Prefs(context).values.language.ifEmpty { return context }
    return context.createConfigurationContext(Configuration(context.resources.configuration).apply { setLocales(LocaleList.forLanguageTags(tag)) })
  }
}
