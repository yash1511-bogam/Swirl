package app.bitrig.swirl.ui.theme

import androidx.compose.material3.ColorScheme
import androidx.compose.material3.Typography
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.ReadOnlyComposable
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.ExperimentalTextApi
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.Font
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontVariation
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.em
import androidx.compose.ui.unit.sp
import app.bitrig.swirl.R

/** Swirl looks the way it does on an iPhone and iPad, unless the person turns on Material You in the settings. */
val LocalIsMaterial = staticCompositionLocalOf { false }
val isMaterial: Boolean @Composable @ReadOnlyComposable get() = LocalIsMaterial.current

/** What only Swirl's own look has, with the values from iOS/App/Look/Palette.swift. */
data class Tones(
  /** Things inside a card, one step further from the canvas. */
  val well: Color,
  /** The fine edge of a card. */
  val hairline: Color,
  /** Between the rows of a card. */
  val separator: Color,
  /** Below what floats, such as a menu or a round button. */
  val floating: Color,
  /** A switch that's on, whatever the accent is. */
  val on: Color,
  /** A switch that's off, and what's left of a progress bar. */
  val off: Color,
)

val LocalTones = staticCompositionLocalOf { tones(false) }

internal fun tones(isDark: Boolean) = if (isDark) Tones(
  well = Color.White.copy(alpha = 0.075f), hairline = Color.White.copy(alpha = 0.07f), separator = Color(0x99545458), floating = Color(0xFF242529),
  on = Color(0xFF30D158), off = Color(0xFF3B3B40))
else Tones(
  well = Color(0.1f, 0.15f, 0.3f, 0.055f), hairline = Color.Black.copy(alpha = 0.045f), separator = Color(0x2E3C3C43), floating = Color.White,
  on = Color(0xFF34C759), off = Color(0xFFD5D6DA))

private val ink = Color(0xFF000000)
private val quietLight = Color(0x993C3C43)
private val quietDark = Color(0x99EBEBF5)

/** The iPhone's colours in Material's places, so that everything that's drawn with Material's names has them. */
internal val appleLight: ColorScheme = lightColorScheme(
  primary = Color(0xFF007AFF), onPrimary = Color.White, primaryContainer = Color(0xFFDDEDFF), onPrimaryContainer = Color(0xFF007AFF), inversePrimary = Color(0xFF0A95FF),
  secondary = Color(0xFF007AFF), onSecondary = Color.White, secondaryContainer = Color(0xFFE3E5EA), onSecondaryContainer = ink,
  tertiary = Color(0xFF007AFF), onTertiary = Color.White, tertiaryContainer = Color(0xFFEBECEF), onTertiaryContainer = quietLight,
  error = Color(0xFFFF383C), onError = Color.White, errorContainer = Color(0xFFFFE3E4), onErrorContainer = Color(0xFFD70015),
  background = Color(0xFFEFF1F5), onBackground = ink, surface = Color(0xFFEFF1F5), onSurface = ink, surfaceVariant = Color(0xFFDADBDF), onSurfaceVariant = quietLight,
  outline = Color(0x4D3C3C43), outlineVariant = Color(0x2E3C3C43), inverseSurface = Color(0xFF1B1C1F), inverseOnSurface = Color.White, surfaceTint = Color.Transparent,
  surfaceBright = Color.White, surfaceDim = Color(0xFFE3E5EA), surfaceContainerLowest = Color.White, surfaceContainerLow = Color(0xFFF7F8FA), surfaceContainer = Color(0xFFEFF1F5),
  surfaceContainerHigh = Color.White, surfaceContainerHighest = Color(0xFFE3E5EA), scrim = Color.Black)

internal val appleDark: ColorScheme = darkColorScheme(
  primary = Color(0xFF0A95FF), onPrimary = Color.White, primaryContainer = Color(0xFF0E2C45), onPrimaryContainer = Color(0xFF0A95FF), inversePrimary = Color(0xFF007AFF),
  secondary = Color(0xFF0A95FF), onSecondary = Color.White, secondaryContainer = Color(0xFF35363B), onSecondaryContainer = Color.White,
  tertiary = Color(0xFF0A95FF), onTertiary = Color.White, tertiaryContainer = Color(0xFF2D2E33), onTertiaryContainer = quietDark,
  error = Color(0xFFFF4245), onError = Color.White, errorContainer = Color(0xFF45191B), onErrorContainer = Color(0xFFFF6165),
  background = Color(0xFF09090B), onBackground = Color.White, surface = Color(0xFF09090B), onSurface = Color.White, surfaceVariant = Color(0xFF3B3B40), onSurfaceVariant = quietDark,
  outline = Color(0x4DEBEBF5), outlineVariant = Color(0x99545458), inverseSurface = Color.White, inverseOnSurface = ink, surfaceTint = Color.Transparent,
  surfaceBright = Color(0xFF2D2E33), surfaceDim = Color(0xFF09090B), surfaceContainerLowest = Color(0xFF000000), surfaceContainerLow = Color(0xFF131417), surfaceContainer = Color(0xFF1B1C1F),
  surfaceContainerHigh = Color(0xFF1B1C1F), surfaceContainerHighest = Color(0xFF2D2E33), scrim = Color.Black)

internal fun appleStatusColors(scheme: ColorScheme, isDark: Boolean) = StatusColors(
  download = scheme.primary, upload = if (isDark) Color(0xFF30D158) else Color(0xFF34C759), checking = if (isDark) Color(0xFFDB34F2) else Color(0xFFCB30E0),
  warning = if (isDark) Color(0xFFFF9230) else Color(0xFFFF8D28), error = scheme.error, resting = Color(0xFF8E8E93))

/** Inter, which anyone may use, is the nearest to the iPhone's own typeface. Scripts it doesn't have come from Android. */
@OptIn(ExperimentalTextApi::class)
private fun inter(size: Float) = FontFamily(
  listOf(400, 500, 600, 700).map {
    Font(R.font.inter, FontWeight(it), variationSettings = FontVariation.Settings(FontVariation.weight(it), FontVariation.Setting("opsz", size)))
  })

private val text = inter(14f)
private val display = inter(32f)

/** The iPhone's text styles in Material's places. */
internal val appleTypography: Typography = run {
  fun style(size: Int, line: Int, weight: FontWeight = FontWeight.Normal, family: FontFamily = text, spacing: Float = -0.012f) =
    TextStyle(fontFamily = family, fontWeight = weight, fontSize = size.sp, lineHeight = line.sp, letterSpacing = spacing.em)

  val largeTitle = style(34, 41, FontWeight.Bold, display, -0.018f)
  val title1 = style(28, 34, FontWeight.Bold, display, -0.016f)
  val title2 = style(22, 28, FontWeight.Bold, display, -0.014f)
  val title3 = style(20, 25, FontWeight.SemiBold, display, -0.014f)
  val headline = style(17, 22, FontWeight.SemiBold)
  val body = style(17, 22)
  val subheadline = style(15, 20)
  val footnote = style(13, 18, spacing = -0.004f)
  val caption = style(12, 16, FontWeight.Medium, spacing = 0f)
  val small = style(11, 13, FontWeight.Medium, spacing = 0.002f)
  val label = style(15, 20, FontWeight.SemiBold)
  Typography(
    displayLarge = style(56, 62, FontWeight.Bold, display, -0.02f), displayMedium = style(44, 50, FontWeight.Bold, display, -0.02f), displaySmall = largeTitle,
    headlineLarge = largeTitle, headlineMedium = title1, headlineSmall = title2, titleLarge = title3, titleMedium = headline, titleSmall = headline,
    bodyLarge = body, bodyMedium = subheadline, bodySmall = footnote, labelLarge = label, labelMedium = caption, labelSmall = small,
    displayLargeEmphasized = style(56, 62, FontWeight.Bold, display, -0.02f), displayMediumEmphasized = style(44, 50, FontWeight.Bold, display, -0.02f), displaySmallEmphasized = largeTitle,
    headlineLargeEmphasized = largeTitle, headlineMediumEmphasized = title1, headlineSmallEmphasized = title2, titleLargeEmphasized = headline, titleMediumEmphasized = headline,
    titleSmallEmphasized = headline, bodyLargeEmphasized = headline, bodyMediumEmphasized = label, bodySmallEmphasized = footnote.copy(fontWeight = FontWeight.SemiBold),
    labelLargeEmphasized = label, labelMediumEmphasized = caption.copy(fontWeight = FontWeight.SemiBold), labelSmallEmphasized = small.copy(fontWeight = FontWeight.SemiBold))
}
