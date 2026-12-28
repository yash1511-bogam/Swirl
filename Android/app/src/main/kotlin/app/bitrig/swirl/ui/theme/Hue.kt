package app.bitrig.swirl.ui.theme

import androidx.compose.runtime.Composable
import androidx.compose.ui.graphics.Color

/** The colours of the signs in the settings and the setup, the same on the iPhone and the Mac. A sign is only its colour, with nothing behind it. */
enum class Hue(private val light: Color, private val dark: Color) {
  Graphite(Color(0xFF5F6672), Color(0xFFAEB4BF)),
  Coral(Color(0xFFE5484D), Color(0xFFFF6B6B)),
  Orange(Color(0xFFD9730D), Color(0xFFFF9F45)),
  Amber(Color(0xFFB7791F), Color(0xFFF5C04E)),
  Rose(Color(0xFFD6336C), Color(0xFFFF7AA2)),
  Green(Color(0xFF2B8A3E), Color(0xFF5FD07A)),
  Teal(Color(0xFF0B8577), Color(0xFF3FD0BC)),
  Sky(Color(0xFF0C7FB0), Color(0xFF5CC8F5)),
  Blue(Color(0xFF0A6CE0), Color(0xFF4DA3FF));

  val color: Color @Composable get() = if (LocalIsDark.current) dark else light
}
