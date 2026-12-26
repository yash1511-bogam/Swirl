package app.bitrig.swirl.system

import android.util.Log
import app.bitrig.swirl.BuildConfig

/**
 * Notes for whoever is working on the app. They aren't in release builds at all, and never say what someone
 * downloads: no links, names, folders or accounts, only what kind of thing happened.
 */
inline fun trace(tag: String = "Swirl", words: () -> String) {
  if (BuildConfig.DEBUG) Log.d(tag, words())
}
