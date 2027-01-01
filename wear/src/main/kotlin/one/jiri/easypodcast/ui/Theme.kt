package one.jiri.easypodcast.ui

import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.graphics.Color
import androidx.wear.compose.foundation.LocalReduceMotion
import androidx.wear.compose.material3.ColorScheme
import androidx.wear.compose.material3.MaterialTheme

val Muted = Color(0xFFC8C8C8)
val Surface = Color(0xFF1C1C1C)
val Outline = Color(0xFF8A8A8A)

private val BlackAndWhite =
    ColorScheme(
        primary = Color.White,
        primaryDim = Muted,
        primaryContainer = Surface,
        onPrimary = Color.Black,
        onPrimaryContainer = Color.White,
        secondary = Color.White,
        secondaryDim = Muted,
        secondaryContainer = Surface,
        onSecondary = Color.Black,
        onSecondaryContainer = Color.White,
        tertiary = Color.White,
        tertiaryDim = Muted,
        tertiaryContainer = Surface,
        onTertiary = Color.Black,
        onTertiaryContainer = Color.White,
        surfaceContainerLow = Surface,
        surfaceContainer = Surface,
        surfaceContainerHigh = Surface,
        onSurface = Color.White,
        onSurfaceVariant = Muted,
        outline = Outline,
        outlineVariant = Outline,
        error = Color.White,
        errorDim = Muted,
        errorContainer = Surface,
        onError = Color.Black,
        onErrorContainer = Color.White,
    )

/** The dimmed screen must stay mostly black, so its buttons are not filled. */
private val Dimmed = BlackAndWhite.copy(primary = Color.Black, onPrimary = Color.White, surfaceContainer = Color.Black)

@Composable
fun WatchTheme(ambient: Boolean = false, content: @Composable () -> Unit) {
    CompositionLocalProvider(LocalReduceMotion provides true) {
        MaterialTheme(if (ambient) Dimmed else BlackAndWhite, content = content)
    }
}
