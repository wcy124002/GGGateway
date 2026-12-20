package com.gggateway.app

import androidx.compose.material3.ColorScheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.graphics.Color
import com.gggateway.gateway.AccountTier

private val DarkBackground = Color(0xFF0A0B0D)

internal fun bridgeColors(dark: Boolean): ColorScheme {
    val base = if (dark) darkColorScheme() else lightColorScheme()
    val primary = Color(if (dark) 0xFFFF87B3 else 0xFFDD2E6C)
    val text = Color(if (dark) 0xFFF1F2F4 else 0xFF111318)
    val secondaryText = Color(if (dark) 0xFFA0A5AE else 0xFF5B606A)
    val surface = Color(if (dark) 0xFF16171B else 0xFFFFFFFF)
    val secondarySurface = Color(if (dark) 0xFF202126 else 0xFFF2F3F7)
    val tertiarySurface = Color(if (dark) 0xFF2C2E35 else 0xFFE8EAF0)
    val recessedSurface = Color(if (dark) 0xFF101115 else 0xFFF4F5F8)
    val warning = Color(if (dark) 0xFFFF9F38 else 0xFFEA7300)
    val danger = Color(if (dark) 0xFFF06A72 else 0xFFE02424)
    val border = if (dark) Color.White else text
    val accentContrast = if (dark) Color(0xFF2A0C1A) else Color.White
    val accentSoft = primary.copy(alpha = if (dark) 0.14f else 0.10f)
    return base.copy(
        primary = primary,
        onPrimary = accentContrast,
        primaryContainer = accentSoft,
        onPrimaryContainer = primary,
        secondary = primary,
        onSecondary = accentContrast,
        secondaryContainer = accentSoft,
        onSecondaryContainer = primary,
        tertiary = warning,
        onTertiary = if (dark) Color(0xFF251B10) else Color.White,
        tertiaryContainer = warning.copy(alpha = if (dark) 0.14f else 0.11f),
        onTertiaryContainer = warning,
        error = danger,
        onError = if (dark) Color(0xFF2A1418) else Color.White,
        errorContainer = danger.copy(alpha = if (dark) 0.14f else 0.10f),
        onErrorContainer = danger,
        background = if (dark) DarkBackground else secondarySurface,
        onBackground = text,
        surface = surface,
        onSurface = text,
        surfaceVariant = tertiarySurface,
        onSurfaceVariant = secondaryText,
        surfaceContainerLowest = recessedSurface,
        surfaceContainerLow = secondarySurface,
        surfaceContainer = secondarySurface,
        surfaceContainerHigh = tertiarySurface,
        surfaceContainerHighest = tertiarySurface,
        surfaceDim = recessedSurface,
        surfaceBright = surface,
        surfaceTint = primary,
        outline = Color(if (dark) 0xFF8E949E else 0xFF747984),
        outlineVariant = border.copy(alpha = if (dark) 0.06f else 0.08f),
        inverseSurface = if (dark) Color(0xFFF2F3F7) else Color(0xFF202126),
        inverseOnSurface = if (dark) Color(0xFF111318) else Color(0xFFF1F2F4),
        inversePrimary = Color(if (dark) 0xFFDD2E6C else 0xFFFF87B3),
    )
}

@Composable
private fun themeColor(light: Long, dark: Long): Color =
    Color(if (MaterialTheme.colorScheme.background == DarkBackground) dark else light)

@Composable
internal fun strongBorderColor(): Color =
    MaterialTheme.colorScheme.outlineVariant.copy(alpha = if (MaterialTheme.colorScheme.background == DarkBackground) 0.12f else 0.14f)

@Composable
internal fun positive(): Color = themeColor(0xFF1D8A4B, 0xFF47C27E)

@Composable
internal fun pendingAccountColor(): Color = MaterialTheme.colorScheme.tertiary

@Composable
internal fun isBridgeDarkTheme(): Boolean = MaterialTheme.colorScheme.background == DarkBackground

@Composable
internal fun progressTrackColor(): Color =
    if (isBridgeDarkTheme()) Color.White.copy(alpha = 0.10f) else Color(0xFF111318).copy(alpha = 0.08f)

@Composable
internal fun thinkingColor(): Color = themeColor(0xFFEA7300, 0xFFFF9F38)

@Composable
internal fun toolInputColor(): Color = themeColor(0xFF7C3AED, 0xFFA78BFA)

@Composable
internal fun captureSyntaxKeyColor(): Color = themeColor(0xFF7A3E9D, 0xFFD7A6F2)

@Composable
internal fun captureSyntaxStringColor(): Color = themeColor(0xFF1D7A55, 0xFF8FD6AE)

@Composable
internal fun captureSyntaxScalarColor(): Color = themeColor(0xFFB0560B, 0xFFF2B37A)

@Composable
internal fun tierColor(tier: AccountTier): Color = when (tier) {
    AccountTier.FREE -> thinkingColor()
    AccountTier.PRO, AccountTier.PRO_TRIAL -> themeColor(0xFF2563EB, 0xFF60A5FA)
    AccountTier.ULTRA, AccountTier.ULTRA_TRIAL -> themeColor(0xFFDC2626, 0xFFF87171)
    AccountTier.UNKNOWN -> MaterialTheme.colorScheme.onSurfaceVariant
}
