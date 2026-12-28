package app.bitrig.swirl.ui.theme

import android.app.UiModeManager
import android.os.Build
import android.os.PowerManager
import android.provider.Settings
import android.view.WindowManager
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.MaterialExpressiveTheme
import androidx.compose.material3.MotionScheme
import androidx.compose.material3.Typography
import androidx.compose.material3.dynamicDarkColorScheme
import androidx.compose.material3.dynamicLightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.lifecycle.compose.LifecycleResumeEffect
import app.bitrig.swirl.feel.HapticSettings
import app.bitrig.swirl.feel.LocalHaptics
import app.bitrig.swirl.feel.LocalReduceMotion
import app.bitrig.swirl.feel.rememberHaptics
import app.bitrig.swirl.glass.GlassQuality
import app.bitrig.swirl.glass.LocalGlassQuality
import app.bitrig.swirl.glass.LocalLight
import app.bitrig.swirl.glass.rememberLight
import app.bitrig.swirl.store.PrefValues

val LocalStatusColors = staticCompositionLocalOf { statusColors(swirlLight, false) }
val LocalIsDark = staticCompositionLocalOf { false }

/** What's set in Android's own settings, looked at again whenever the app comes forward. */
private data class DeviceState(val savesPower: Boolean, val removesAnimations: Boolean, val blurs: Boolean, val contrast: Float)

@Composable
private fun rememberDeviceState(): DeviceState {
  val context = LocalContext.current
  fun read() = DeviceState(
    context.getSystemService(PowerManager::class.java).isPowerSaveMode,
    Settings.Global.getFloat(context.contentResolver, Settings.Global.ANIMATOR_DURATION_SCALE, 1f) == 0f,
    Build.VERSION.SDK_INT < 31 || context.getSystemService(WindowManager::class.java).isCrossWindowBlurEnabled,
    if (Build.VERSION.SDK_INT >= 34) context.getSystemService(UiModeManager::class.java).contrast else 0f)

  var state by remember { mutableStateOf(read()) }
  LifecycleResumeEffect(Unit) {
    state = read()
    onPauseOrDispose {}
  }
  return state
}

/**
 * @param appearance "system", "light" or "dark".
 */
@Composable
fun SwirlTheme(prefs: PrefValues, appearance: String, hapticSettings: () -> HapticSettings, content: @Composable () -> Unit) {
  val isDark = when (appearance) {
    "light" -> false
    "dark" -> true
    else -> isSystemInDarkTheme()
  }
  val context = LocalContext.current
  val device = rememberDeviceState()
  val isMaterial = prefs.usesMaterialYou
  val isDynamic = isMaterial && Build.VERSION.SDK_INT >= 31
  val scheme = remember(isDark, isMaterial, isDynamic, device.contrast, context) {
    val base = when {
      isDynamic -> if (isDark) dynamicDarkColorScheme(context) else dynamicLightColorScheme(context)
      isMaterial -> if (isDark) swirlDark else swirlLight
      isDark -> appleDark
      else -> appleLight
    }
    // The wallpaper's colours follow the contrast that's set in Android by themselves.
    if (isDynamic || device.contrast < 0.4f) base else {
      val ink = if (isDark) Color.White else Color.Black
      base.copy(onSurface = ink, onSurfaceVariant = ink, outline = if (isDark) Color(0xFFD5DAE4) else Color(0xFF2A2F36), outlineVariant = base.outline)
    }
  }
  val quality = when {
    prefs.reduceTransparency || !device.blurs || device.contrast >= 0.9f -> GlassQuality.Solid
    Build.VERSION.SDK_INT >= 33 -> GlassQuality.Refracting
    Build.VERSION.SDK_INT >= 31 -> GlassQuality.Blurring
    else -> GlassQuality.Solid
  }
  val haptics = rememberHaptics(hapticSettings)
  CompositionLocalProvider(
    LocalIsMaterial provides isMaterial,
    LocalTones provides remember(isDark) { tones(isDark) },
    LocalStatusColors provides remember(scheme, isDark, isMaterial) { if (isMaterial) statusColors(scheme, isDark) else appleStatusColors(scheme, isDark) },
    LocalIsDark provides isDark,
    LocalHaptics provides haptics,
    // Compose's own, such as when something is held, follow the same settings.
    LocalHapticFeedback provides haptics,
    LocalReduceMotion provides device.removesAnimations,
    LocalGlassQuality provides quality,
    LocalFolds provides rememberFolds(),
    LocalIsLeftHanded provides prefs.isLeftHanded,
    LocalLight provides rememberLight(prefs.followsTilt && !device.savesPower && !device.removesAnimations && quality != GlassQuality.Solid),
  ) {
    MaterialExpressiveTheme(colorScheme = scheme, motionScheme = MotionScheme.expressive(), typography = if (isMaterial) Typography() else appleTypography) {
      // Words outside of Material's own surfaces would be black, also in the dark.
      CompositionLocalProvider(LocalContentColor provides scheme.onSurface, content = content)
    }
  }
}
