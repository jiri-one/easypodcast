package one.jiri.easypodcast.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.wear.compose.foundation.lazy.TransformingLazyColumn
import androidx.wear.compose.foundation.lazy.itemsIndexed
import androidx.wear.compose.foundation.lazy.rememberTransformingLazyColumnState
import androidx.wear.compose.material3.Button
import androidx.wear.compose.material3.ButtonDefaults
import androidx.wear.compose.material3.MaterialTheme
import androidx.wear.compose.material3.ScreenScaffold
import androidx.wear.compose.material3.Text
import one.jiri.easypodcast.Episode
import one.jiri.easypodcast.R

@Composable
fun ListScreen(episodes: List<Episode>, note: String?, onPlay: (Episode) -> Unit) {
    if (episodes.isEmpty()) return EmptyScreen(note)
    val list = rememberTransformingLazyColumnState()
    ScreenScaffold(list) { padding ->
        TransformingLazyColumn(state = list, contentPadding = padding) {
            // With keys the list would follow the old first episode and hide a new one above it.
            itemsIndexed(episodes) { index, episode ->
                EpisodeButton(
                    episode,
                    main = index == 0,
                    Modifier.minimumVerticalContentPadding(ButtonDefaults.minimumVerticalListContentPadding),
                ) {
                    onPlay(episode)
                }
            }
            if (note != null) item { Note(note) }
        }
    }
}

@Composable
private fun EpisodeButton(episode: Episode, main: Boolean, modifier: Modifier, onClick: () -> Unit) {
    Button(
        onClick,
        modifier.fillMaxWidth(),
        colors = if (main) ButtonDefaults.buttonColors() else ButtonDefaults.outlinedButtonColors(),
        border = if (main) null else ButtonDefaults.outlinedButtonBorder(enabled = true),
        secondaryLabel = {
            Column {
                Text(episode.podcast, maxLines = 1, overflow = TextOverflow.Ellipsis)
                FitText(LocalContext.current.timeAndSize(episode), textAlign = TextAlign.Start)
            }
        },
        label = { Text(episode.title, maxLines = 2, overflow = TextOverflow.Ellipsis) },
    )
}

@Composable
private fun EmptyScreen(note: String?) {
    ScreenScaffold {
        Column(Modifier.fillMaxSize(), Arrangement.Center, Alignment.CenterHorizontally) {
            Text(
                stringResource(R.string.empty),
                Modifier.fillMaxWidth(0.8f).padding(bottom = 8.dp),
                style = MaterialTheme.typography.titleMedium,
                textAlign = TextAlign.Center,
            )
            if (note != null) Note(note)
        }
    }
}

@Composable
private fun Note(text: String) {
    Text(
        text,
        Modifier.fillMaxWidth(0.8f),
        color = MaterialTheme.colorScheme.onSurfaceVariant,
        style = MaterialTheme.typography.bodyMedium,
        textAlign = TextAlign.Center,
    )
}
