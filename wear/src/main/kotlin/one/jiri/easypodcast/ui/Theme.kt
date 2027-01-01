package one.jiri.easypodcast.ui

import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.graphics.Color
import androidx.wear.compose.foundation.LocalReduceMotion
import androidx.wear.compose.material3.ColorScheme
import androidx.wear.compose.material3.MaterialTheme

val Muted = Color(0xFFC8C8C8)

private val BlackAndWhite =
    ColorScheme(
        primary = Color.White,
        onPrimary = Color.Black,
        surfaceContainer = Color(0xFF1C1C1C),
        onSurface = Color.White,
        onSurfaceVariant = Muted,
        outline = Color(0xFF8A8A8A),
    )

/** The dimmed screen must stay mostly black, so its buttons are not filled. */
private val Dimmed = BlackAndWhite.copy(primary = Color.Black, onPrimary = Color.White)

@Composable
fun WatchTheme(ambient: Boolean = false, content: @Composable () -> Unit) {
    CompositionLocalProvider(LocalReduceMotion provides true) {
        MaterialTheme(if (ambient) Dimmed else BlackAndWhite, content = content)
    }
}
