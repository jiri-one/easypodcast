package one.jiri.easypodcast

import android.content.ComponentName
import android.content.Intent
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.repeatOnLifecycle
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.Player
import androidx.media3.common.util.Util
import androidx.media3.session.MediaController
import androidx.media3.session.SessionToken
import androidx.wear.compose.foundation.AmbientMode
import androidx.wear.compose.foundation.rememberAmbientModeManager
import androidx.wear.compose.material3.AppScaffold
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.delay
import kotlinx.coroutines.guava.await
import kotlinx.coroutines.launch
import one.jiri.easypodcast.ui.AmbientScreen
import one.jiri.easypodcast.ui.ListScreen
import one.jiri.easypodcast.ui.PlayerScreen
import one.jiri.easypodcast.ui.WatchTheme
import one.jiri.easypodcast.ui.clockTime
import one.jiri.easypodcast.ui.note
import one.jiri.easypodcast.ui.remaining

const val EXTRA_CONTINUE = "continue"

class MainActivity : ComponentActivity() {
    private var player by mutableStateOf<Player?>(null)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        lifecycleScope.launch {
            repeatOnLifecycle(Lifecycle.State.STARTED) {
                val service = SessionToken(this@MainActivity, ComponentName(this@MainActivity, PlayerService::class.java))
                val controller = MediaController.Builder(this@MainActivity, service).buildAsync().await()
                try {
                    player = controller
                    continueFromTile()
                    awaitCancellation()
                } finally {
                    player = null
                    controller.release()
                }
            }
        }
        setContent {
            // Leaving the composition while the screen is dimmed would keep touches turned off for good.
            val ambient = rememberAmbientModeManager().currentAmbientMode is AmbientMode.Ambient
            WatchTheme(ambient) {
                AppScaffold { App(ambient, player) }
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        continueFromTile()
    }

    private fun continueFromTile() {
        val player = player ?: return
        if (intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0) return
        if (!intent.getBooleanExtra(EXTRA_CONTINUE, false)) return
        intent.removeExtra(EXTRA_CONTINUE)
        if (player.currentMediaItem != null) {
            Util.handlePlayButtonAction(player)
        } else {
            Store.library.value.playable.firstOrNull()?.let(player::start)
        }
    }
}

private fun Player.start(episode: Episode) {
    val id = episode.id.toString()
    if (currentMediaItem?.mediaId != id) {
        setMediaItem(MediaItem.Builder().setMediaId(id).build(), episode.state.positionMs)
    }
    Util.handlePlayButtonAction(this)
}

@Composable
fun App(ambient: Boolean, player: Player?) {
    val library by Store.library.collectAsStateWithLifecycle()
    val downloading by Downloads.progress.collectAsStateWithLifecycle()
    val playback = rememberPlayback(player, ambient)
    // A new connection means the app was opened again, and that shows what plays.
    var inList by remember(player) { mutableStateOf(false) }
    val episode = library.episodes.find { it.id == playback?.id }
    val context = LocalContext.current
    if (player == null || playback == null || episode == null || inList) {
        ListScreen(library.playable.take(3), context.note(library, downloading)) {
            inList = false
            player?.start(it)
        }
        return
    }

    BackHandler { inList = true }
    val duration = playback.durationMs ?: episode.durationMs
    val problem = playback.problem?.let { stringResource(it) }
    if (ambient) {
        val time =
            if (playback.playing && duration != null) {
                val end = System.currentTimeMillis() + duration - playback.positionMs
                stringResource(R.string.until, context.clockTime(end))
            } else {
                context.remaining(playback.positionMs, duration)
            }
        AmbientScreen(episode.title, problem ?: time)
    } else {
        PlayerScreen(
            episode.title,
            episode.podcast,
            problem ?: context.remaining(playback.positionMs, duration),
            progress = if (duration == null) 0f else playback.positionMs.toFloat() / duration,
            playback.playing,
            onPlayPause = { Util.handlePlayPauseButtonAction(player) },
            onBack = player::seekBack,
            onForward = player::seekForward,
        )
    }
}

private data class Playback(
    val id: Long,
    val playing: Boolean,
    val positionMs: Long,
    val durationMs: Long?,
    val problem: Int?,
)

private fun Player.playback(): Playback? {
    val id = currentMediaItem?.mediaId?.toLongOrNull() ?: return null
    return Playback(
        id,
        playing = !Util.shouldShowPlayButton(this),
        positionMs = currentPosition,
        durationMs = duration.takeIf { it != C.TIME_UNSET },
        problem =
            when {
                playerError != null -> R.string.playback_failed
                playbackSuppressionReason == Player.PLAYBACK_SUPPRESSION_REASON_UNSUITABLE_AUDIO_OUTPUT ->
                    R.string.connect_headphones
                else -> null
            },
    )
}

@Composable
private fun rememberPlayback(player: Player?, ambient: Boolean): Playback? {
    var playback by remember(player) { mutableStateOf(player?.playback()) }
    DisposableEffect(player) {
        val listener =
            object : Player.Listener {
                override fun onEvents(player: Player, events: Player.Events) {
                    playback = player.playback()
                }
            }
        player?.addListener(listener)
        onDispose { player?.removeListener(listener) }
    }
    if (!ambient && playback?.playing == true) {
        LaunchedEffect(player) {
            while (true) {
                delay(1000)
                playback = player?.playback()
            }
        }
    }
    return playback
}
