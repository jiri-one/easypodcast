package one.jiri.easypodcast.ui

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.focusable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.rotary.onRotaryScrollEvent
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.wear.compose.foundation.requestFocusOnHierarchyActive
import androidx.wear.compose.material3.FilledIconButton
import androidx.wear.compose.material3.Icon
import androidx.wear.compose.material3.MaterialTheme
import androidx.wear.compose.material3.OutlinedIconButton
import androidx.wear.compose.material3.ProgressIndicatorDefaults
import androidx.wear.compose.material3.ScreenScaffold
import androidx.wear.compose.material3.Text
import androidx.wear.compose.material3.drawCircularProgressIndicator
import one.jiri.easypodcast.R

@Composable
fun PlayerScreen(
    title: String,
    podcast: String,
    status: String,
    progress: Float,
    playing: Boolean,
    onPlayPause: () -> Unit,
    onBack: () -> Unit,
    onForward: () -> Unit,
    onVolume: (louder: Boolean) -> Unit,
) {
    val screen = LocalConfiguration.current.screenHeightDp.dp
    ScreenScaffold {
        Box(
            Modifier.fillMaxSize()
                .requestFocusOnHierarchyActive()
                .onRotaryScrollEvent {
                    onVolume(it.verticalScrollPixels > 0)
                    true
                }
                .focusable(),
        ) {
            val colors = ProgressIndicatorDefaults.colors()
            Canvas(Modifier.fillMaxSize().padding(2.dp)) {
                // The gap leaves the curved clock in its usual place.
                drawCircularProgressIndicator(progress, colors, strokeWidth = 5.dp, startAngle = 300f, endAngle = 240f)
            }
            Column(
                Modifier.fillMaxSize().padding(top = clockHeight(), bottom = screen * 0.13f),
                horizontalAlignment = Alignment.CenterHorizontally,
            ) {
                Column(Modifier.weight(1f), Arrangement.Center, Alignment.CenterHorizontally) {
                    Text(
                        podcast,
                        Modifier.fillMaxWidth(0.6f),
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        textAlign = TextAlign.Center,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        style = MaterialTheme.typography.bodyMedium,
                    )
                    Text(
                        title,
                        Modifier.fillMaxWidth(0.76f),
                        textAlign = TextAlign.Center,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                        style = MaterialTheme.typography.titleMedium,
                    )
                }
                Row(
                    Modifier.padding(vertical = 4.dp),
                    Arrangement.spacedBy(6.dp),
                    Alignment.CenterVertically,
                ) {
                    SkipButton("−15", stringResource(R.string.skip_back), onBack)
                    FilledIconButton(onPlayPause, Modifier.size(screen * 0.29f)) {
                        Icon(
                            painterResource(if (playing) R.drawable.ic_pause else R.drawable.ic_play),
                            stringResource(if (playing) R.string.pause else R.string.play),
                            Modifier.size(screen * 0.16f),
                        )
                    }
                    SkipButton("+30", stringResource(R.string.skip_forward), onForward)
                }
                FitText(status, Modifier.fillMaxWidth(0.66f), MaterialTheme.typography.titleMedium)
            }
        }
    }
}

@Composable
private fun SkipButton(seconds: String, description: String, onClick: () -> Unit) {
    OutlinedIconButton(onClick, Modifier.size(48.dp).semantics { contentDescription = description }) {
        Text(seconds, style = MaterialTheme.typography.titleMedium)
    }
}
