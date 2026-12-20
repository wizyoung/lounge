package com.lounge.remote.ui.theme

import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.graphics.Color

object LoungeColors {
  val Obsidian = Color(0xFF07080D)
  val StageBlack = Color(0xFF05060A)
  val BezelDark = Color(0xFF090B12)
  val CardSurface = Color(0xFF141824)
  val GlassSurface = Color(0x18FFFFFF)
  val GlassBorder = Color(0x22FFFFFF)
  val AccentRose = Color(0xFFFB7299)
  val LiveGreen = Color(0xFF32D74B)
  val WarningAmber = Color(0xFFFF9F0A)
  val ErrorRed = Color(0xFFFF453A)
  val TextPrimary = Color(0xFFF5F7FA)
  val TextSecondary = Color(0x99FFFFFF)
}

fun parseHexColor(hex: String?, fallback: Color = LoungeColors.AccentRose): Color {
  val cleaned = hex?.trim()?.removePrefix("#").orEmpty()
  if (cleaned.length != 6) return fallback
  val rgb = cleaned.toLongOrNull(16) ?: return fallback
  return Color(0xFF000000L or rgb)
}

private val LoungeDarkScheme = darkColorScheme(
  primary = LoungeColors.AccentRose,
  onPrimary = Color.White,
  secondary = LoungeColors.LiveGreen,
  onSecondary = Color.Black,
  background = LoungeColors.Obsidian,
  onBackground = LoungeColors.TextPrimary,
  surface = LoungeColors.CardSurface,
  onSurface = LoungeColors.TextPrimary,
  surfaceVariant = Color(0xFF1D2232),
  onSurfaceVariant = LoungeColors.TextSecondary,
  outline = LoungeColors.GlassBorder,
  error = LoungeColors.ErrorRed,
)

@Composable
fun LoungeTheme(content: @Composable () -> Unit) {
  MaterialTheme(
    colorScheme = LoungeDarkScheme,
    content = content,
  )
}
