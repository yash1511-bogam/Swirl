package app.bitrig.swirl.system

import android.content.ComponentName
import android.content.Context
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.os.Build
import androidx.core.content.edit
import app.bitrig.swirl.store.PrefValues

/**
 * The icon on the home screen: Swirl's own, or with Material You one in the colours of the wallpaper. Each belongs to a name of its own for the
 * same activity in the manifest, and only one of the two is turned on.
 */
object AppIcon {
  private const val OWN = "app.bitrig.swirl.Launcher"
  private const val WALLPAPER = "app.bitrig.swirl.LauncherMaterial"
  /** Does nothing. Turning it on or off tells the home screen that something about the app has changed. */
  private const val BELL = "app.bitrig.swirl.IconBell"

  /** Must not be called while the app is open: some home screens close an app whose icon changes. */
  fun follow(context: Context, prefs: PrefValues) = attempt {
    val isMaterial = prefs.usesMaterialYou && Build.VERSION.SDK_INT >= 31
    val hasChanged = isOn(context, WALLPAPER, false) != isMaterial
    // The new one first, or for a moment there's none at all.
    if (hasChanged) for ((name, on) in listOf(WALLPAPER to isMaterial, OWN to !isMaterial).sortedByDescending { it.second }) set(context, name, on)
    if (!isMaterial) return@attempt
    // Home screens keep pictures of the icons, and only look again when they hear from the app.
    val file = context.getSharedPreferences("icon", Context.MODE_PRIVATE)
    val colours = colours(context)
    if (file.getString("colours", null) == colours) return@attempt
    file.edit { putString("colours", colours) }
    if (!hasChanged) set(context, BELL, !isOn(context, BELL, false))
  }

  private fun colours(context: Context): String {
    if (Build.VERSION.SDK_INT < 31) return ""
    val isNight = context.resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK == Configuration.UI_MODE_NIGHT_YES
    return listOf(android.R.color.system_accent1_100, android.R.color.system_accent1_600).joinToString { context.getColor(it).toString() } + isNight
  }

  private fun isOn(context: Context, name: String, usually: Boolean) = when (context.packageManager.getComponentEnabledSetting(ComponentName(context, name))) {
    PackageManager.COMPONENT_ENABLED_STATE_ENABLED -> true
    PackageManager.COMPONENT_ENABLED_STATE_DEFAULT -> usually
    else -> false
  }

  private fun set(context: Context, name: String, on: Boolean) = context.packageManager.setComponentEnabledSetting(
    ComponentName(context, name), if (on) PackageManager.COMPONENT_ENABLED_STATE_ENABLED else PackageManager.COMPONENT_ENABLED_STATE_DISABLED, PackageManager.DONT_KILL_APP)
}
