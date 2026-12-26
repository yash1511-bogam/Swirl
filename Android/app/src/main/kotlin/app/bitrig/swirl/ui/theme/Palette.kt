package app.bitrig.swirl.ui.theme

import androidx.compose.material3.ColorScheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.ui.graphics.Color
import kotlin.math.atan2
import kotlin.math.cos
import kotlin.math.hypot
import kotlin.math.sin
import androidx.compose.ui.graphics.colorspace.ColorSpaces

/** Swirl's own colours, from the blue, violet and gold of its icon. */
internal val swirlLight: ColorScheme = lightColorScheme(
  primary = Color(0xFF0B61A4), onPrimary = Color.White, primaryContainer = Color(0xFFD2E4FF), onPrimaryContainer = Color(0xFF00497F),
  inversePrimary = Color(0xFFA0C9FF), secondary = Color(0xFF6349AB), onSecondary = Color.White, secondaryContainer = Color(0xFFE7DEFF),
  onSecondaryContainer = Color(0xFF4B3092), tertiary = Color(0xFF7D5800), onTertiary = Color.White, tertiaryContainer = Color(0xFFFFDEA6),
  onTertiaryContainer = Color(0xFF5E4200), error = Color(0xFFBA1A1A), onError = Color.White, errorContainer = Color(0xFFFFDAD6),
  onErrorContainer = Color(0xFF93000A), background = Color(0xFFF7F9FE), onBackground = Color(0xFF191C20), surface = Color(0xFFF7F9FE),
  onSurface = Color(0xFF191C20), surfaceVariant = Color(0xFFDEE3EC), onSurfaceVariant = Color(0xFF424850), outline = Color(0xFF727881),
  outlineVariant = Color(0xFFC2C7D0), inverseSurface = Color(0xFF2E3135), inverseOnSurface = Color(0xFFEFF1F6), surfaceTint = Color(0xFF0B61A4),
  surfaceBright = Color(0xFFF7F9FE), surfaceDim = Color(0xFFD8DAE0), surfaceContainerLowest = Color.White, surfaceContainerLow = Color(0xFFF1F4F9),
  surfaceContainer = Color(0xFFEBEEF4), surfaceContainerHigh = Color(0xFFE6E8EE), surfaceContainerHighest = Color(0xFFE0E2E8), scrim = Color.Black)

internal val swirlDark: ColorScheme = darkColorScheme(
  primary = Color(0xFF9FCAFF), onPrimary = Color(0xFF003259), primaryContainer = Color(0xFF00497F), onPrimaryContainer = Color(0xFFD2E4FF),
  inversePrimary = Color(0xFF0B61A4), secondary = Color(0xFFCDBDFF), onSecondary = Color(0xFF34147A), secondaryContainer = Color(0xFF4B3092),
  onSecondaryContainer = Color(0xFFE7DEFF), tertiary = Color(0xFFFFBA31), onTertiary = Color(0xFF422C00), tertiaryContainer = Color(0xFF5E4200),
  onTertiaryContainer = Color(0xFFFFDEA6), error = Color(0xFFFFB4AB), onError = Color(0xFF690005), errorContainer = Color(0xFF93000A),
  onErrorContainer = Color(0xFFFFDAD6), background = Color(0xFF101216), onBackground = Color(0xFFE1E2E8), surface = Color(0xFF101216),
  onSurface = Color(0xFFE1E2E8), surfaceVariant = Color(0xFF424850), onSurfaceVariant = Color(0xFFC2C7D0), outline = Color(0xFF8C919A),
  outlineVariant = Color(0xFF424850), inverseSurface = Color(0xFFE1E2E8), inverseOnSurface = Color(0xFF2E3135), surfaceTint = Color(0xFF9FCAFF),
  surfaceBright = Color(0xFF36393E), surfaceDim = Color(0xFF101216), surfaceContainerLowest = Color(0xFF0B0E11), surfaceContainerLow = Color(0xFF181B1F),
  surfaceContainer = Color(0xFF1C1F24), surfaceContainerHigh = Color(0xFF272A2F), surfaceContainerHighest = Color(0xFF32353A), scrim = Color.Black)

/** Colours that mean something. They lean a little towards the theme so they belong to it, without changing their meaning. */
data class StatusColors(val download: Color, val upload: Color, val checking: Color, val warning: Color, val error: Color, val resting: Color)

internal fun statusColors(scheme: ColorScheme, isDark: Boolean) = StatusColors(
  download = scheme.primary,
  upload = harmonised(if (isDark) Color(0xFF79DB8B) else Color(0xFF1B7F3B), scheme.primary),
  checking = harmonised(if (isDark) Color(0xFFD6BAFF) else Color(0xFF7C3FC0), scheme.primary),
  warning = harmonised(if (isDark) Color(0xFFFFB868) else Color(0xFF9A5B00), scheme.primary),
  error = scheme.error,
  resting = scheme.outline)

/** Turns a colour's hue towards another by half of the way, and 15° at most. */
internal fun harmonised(color: Color, towards: Color): Color {
  val a = color.convert(ColorSpaces.Oklab)
  val b = towards.convert(ColorSpaces.Oklab)
  val hue = atan2(a.blue, a.green)
  var turn = atan2(b.blue, b.green) - hue
  val whole = (2 * Math.PI).toFloat()
  if (turn > whole / 2) turn -= whole
  if (turn < -whole / 2) turn += whole
  val most = Math.toRadians(15.0).toFloat()
  val new = hue + (turn / 2).coerceIn(-most, most)
  val strength = hypot(a.green, a.blue)
  return Color(a.red, strength * cos(new), strength * sin(new), 1f, ColorSpaces.Oklab).convert(ColorSpaces.Srgb)
}
