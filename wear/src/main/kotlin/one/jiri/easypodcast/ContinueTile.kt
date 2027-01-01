package one.jiri.easypodcast

import android.content.ComponentName
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.toArgb
import androidx.wear.protolayout.ActionBuilders.booleanExtra
import androidx.wear.protolayout.ActionBuilders.launchAction
import androidx.wear.protolayout.DimensionBuilders.expand
import androidx.wear.protolayout.LayoutElementBuilders.LayoutElement
import androidx.wear.protolayout.TimelineBuilders.Timeline
import androidx.wear.protolayout.layout.column
import androidx.wear.protolayout.material3.ColorScheme
import androidx.wear.protolayout.material3.MaterialScope
import androidx.wear.protolayout.material3.Typography
import androidx.wear.protolayout.material3.primaryLayout
import androidx.wear.protolayout.material3.text
import androidx.wear.protolayout.material3.textEdgeButton
import androidx.wear.protolayout.modifiers.clickable
import androidx.wear.protolayout.types.argb
import androidx.wear.protolayout.types.layoutString
import androidx.wear.tiles.Material3TileService
import androidx.wear.tiles.RequestBuilders.TileRequest
import androidx.wear.tiles.TileBuilders.Tile
import androidx.wear.tiles.tile
import one.jiri.easypodcast.ui.Muted
import one.jiri.easypodcast.ui.note
import one.jiri.easypodcast.ui.remaining

private val White = Color.White.toArgb().argb
private val Black = Color.Black.toArgb().argb

val TileColors =
    ColorScheme(primary = White, onPrimary = Black, onSurface = White, onSurfaceVariant = Muted.toArgb().argb)

class ContinueTile : Material3TileService(allowDynamicTheme = false, defaultColorScheme = TileColors) {
    override suspend fun MaterialScope.tileResponse(requestParams: TileRequest): Tile =
        tile(Timeline.fromLayoutElement(tileLayout(Store.library.value)))
}

fun MaterialScope.tileLayout(library: Library): LayoutElement {
    val episode = library.playable.firstOrNull()
    if (episode == null) {
        return primaryLayout(
            mainSlot = {
                column(
                    line(context.getString(R.string.empty), Typography.TITLE_MEDIUM),
                    line(context.note(library, downloading = null).orEmpty(), Typography.BODY_MEDIUM, muted = true, lines = 3),
                    width = expand(),
                )
            },
            onClick = open(play = false),
        )
    }
    val large = deviceConfiguration.screenHeightDp >= 225
    return primaryLayout(
        titleSlot = { line(context.getString(R.string.continue_listening), Typography.TITLE_SMALL, muted = true) },
        mainSlot = {
            column(
                line(episode.title, if (large) Typography.TITLE_LARGE else Typography.TITLE_MEDIUM, lines = 2),
                line(episode.podcast, Typography.BODY_MEDIUM),
                line(context.remaining(episode).orEmpty(), Typography.BODY_MEDIUM, muted = true),
                width = expand(),
            )
        },
        bottomSlot = {
            textEdgeButton(onClick = open(play = true)) { text(context.getString(R.string.play).layoutString) }
        },
        onClick = open(play = false),
    )
}

// The library's default text colour ignores the scheme above.
private fun MaterialScope.line(text: String, typography: Int, muted: Boolean = false, lines: Int = 1) =
    text(
        text.layoutString,
        typography = typography,
        color = if (muted) colorScheme.onSurfaceVariant else colorScheme.onSurface,
        maxLines = lines,
    )

private fun MaterialScope.open(play: Boolean) =
    clickable(
        launchAction(
            ComponentName(context, MainActivity::class.java),
            mapOf(EXTRA_CONTINUE to booleanExtra(play)),
        ),
        id = play.toString(),
    )
