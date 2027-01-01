package one.jiri.easypodcast.ui

import android.content.Context
import android.text.format.DateFormat
import androidx.compose.foundation.text.BasicText
import androidx.compose.foundation.text.TextAutoSize
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.em
import androidx.compose.ui.unit.sp
import androidx.wear.compose.material3.LocalContentColor
import androidx.wear.compose.material3.LocalTextStyle
import androidx.wear.compose.material3.MaterialTheme
import androidx.wear.compose.material3.Text
import java.util.Date
import one.jiri.easypodcast.Episode
import one.jiri.easypodcast.Library
import one.jiri.easypodcast.R
import one.jiri.easypodcast.Waiting

/** Room for the curved clock at the top, which grows with the font. */
@Composable
fun clockHeight() = with(LocalDensity.current) { MaterialTheme.typography.arcMedium.lineHeight.toDp() } + 4.dp

/** The always-on display must stay mostly black, so its letters are only outlined. */
@Composable
fun OutlineText(text: String, style: TextStyle, modifier: Modifier = Modifier, maxLines: Int = 1) {
    val stroke = with(LocalDensity.current) { Stroke(1.dp.toPx()) }
    Text(
        text,
        modifier,
        style = style.copy(drawStyle = stroke),
        textAlign = TextAlign.Center,
        maxLines = maxLines,
        overflow = TextOverflow.Ellipsis,
    )
}

/** One line that shrinks down to 12 dp instead of being cut off by the round screen. */
@Composable
fun FitText(
    text: String,
    modifier: Modifier = Modifier,
    style: TextStyle = LocalTextStyle.current,
    textAlign: TextAlign = TextAlign.Center,
) {
    val smallest = with(LocalDensity.current) { 12.dp.toSp() }
    val color = LocalContentColor.current
    // A fixed line height would hide that a larger font no longer fits.
    val lineHeight = (style.lineHeight.value / style.fontSize.value).em
    BasicText(
        text,
        modifier,
        style = style.copy(color = color, lineHeight = lineHeight, textAlign = textAlign),
        maxLines = 1,
        autoSize = TextAutoSize.StepBased(minFontSize = smallest, maxFontSize = style.fontSize, stepSize = 1.sp),
    )
}

fun Context.remaining(positionMs: Long, durationMs: Long?): String =
    if (durationMs == null || positionMs > durationMs) {
        getString(R.string.elapsed, length(positionMs / 60_000))
    } else {
        getString(R.string.remaining, length(wholeMinutes(durationMs - positionMs)))
    }

/** What is left of a started episode, otherwise its length. */
fun Context.remaining(episode: Episode): String? {
    val duration = episode.durationMs
    return if (episode.state.inProgress) {
        remaining(episode.state.positionMs, duration)
    } else {
        duration?.let { length(wholeMinutes(it)) }
    }
}

fun Context.timeAndSize(episode: Episode): String {
    val size = getString(R.string.megabytes, (episode.bytes ?: 0) / 1_000_000)
    return remaining(episode)?.let { getString(R.string.separator, it, size) } ?: size
}

fun Context.clockTime(epochMs: Long): String = DateFormat.getTimeFormat(this).format(Date(epochMs))

/** Why something the watch should have is not there. */
fun Context.note(library: Library, downloading: Int?): String? =
    when {
        !library.signedIn -> getString(R.string.sign_in)
        downloading != null -> getString(R.string.downloading, downloading)
        library.etag != null && library.wanted.isEmpty() -> getString(R.string.queue_empty)
        library.etag != null && library.missing.isEmpty() -> null
        else ->
            getString(
                when (library.waiting) {
                    Waiting.CHARGER -> R.string.waiting_charger
                    Waiting.WIFI -> R.string.waiting_wifi
                    Waiting.SPACE -> R.string.waiting_space
                    Waiting.RETRY -> R.string.waiting_retry
                }
            )
    }

private fun wholeMinutes(ms: Long) = (ms + 59_999) / 60_000

private fun Context.length(minutes: Long): String {
    val hours = minutes / 60
    return when {
        hours == 0L -> getString(R.string.minutes, minutes)
        minutes % 60 == 0L -> getString(R.string.hours, hours)
        else -> getString(R.string.hours_minutes, hours, minutes % 60)
    }
}
