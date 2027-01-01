package one.jiri.easypodcast.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.wear.compose.material3.MaterialTheme
import androidx.wear.compose.material3.ScreenScaffold

@Composable
fun AmbientScreen(title: String, time: String) {
    ScreenScaffold {
        Column(
            Modifier.fillMaxSize().padding(top = clockHeight()),
            Arrangement.Center,
            Alignment.CenterHorizontally,
        ) {
            OutlineText(title, MaterialTheme.typography.titleLarge, Modifier.fillMaxWidth(0.75f), maxLines = 3)
            OutlineText(time, MaterialTheme.typography.titleMedium, Modifier.padding(top = 8.dp, bottom = 16.dp))
        }
    }
}
