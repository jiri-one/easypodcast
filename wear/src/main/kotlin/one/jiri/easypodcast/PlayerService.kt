package one.jiri.easypodcast

import android.app.PendingIntent
import android.content.Intent
import android.net.Uri
import android.os.PowerManager
import android.os.SystemClock
import android.os.VibrationAttributes
import android.os.VibrationEffect
import android.os.Vibrator
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.ForwardingSimpleBasePlayer
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.exoplayer.ExoPlaybackException
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.extractor.DefaultExtractorsFactory
import androidx.media3.session.DefaultMediaNotificationProvider
import androidx.media3.session.MediaSession
import androidx.media3.session.MediaSession.ControllerInfo
import androidx.media3.session.MediaSession.MediaItemsWithStartPosition
import androidx.media3.session.MediaSessionService
import androidx.media3.ui.WearUnsuitableOutputPlaybackSuppressionResolverListener
import com.google.common.util.concurrent.Futures
import com.google.common.util.concurrent.ListenableFuture
import kotlin.math.abs
import kotlinx.coroutines.Job
import kotlinx.coroutines.MainScope
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.guava.future
import kotlinx.coroutines.launch

class PlayerService : MediaSessionService(), Player.Listener {
    private val scope = MainScope()
    private lateinit var exo: ExoPlayer
    internal lateinit var session: MediaSession
        private set
    private var starting: ListenableFuture<*>? = null
    private var reports: Job? = null
    private var pausedAt: Long? = null
    private var reportedPosition = 0L
    private val library get() = Store.library.value
    private val id get() = exo.currentMediaItem?.mediaId?.toLong()

    override fun onCreate() {
        super.onCreate()
        val audio = AudioAttributes.Builder().setUsage(C.USAGE_MEDIA).setContentType(C.AUDIO_CONTENT_TYPE_SPEECH).build()
        val extractors = DefaultExtractorsFactory().setConstantBitrateSeekingEnabled(true)
        exo = ExoPlayer.Builder(this)
            .setMediaSourceFactory(DefaultMediaSourceFactory(this, extractors))
            .setAudioAttributes(audio, true)
            .setHandleAudioBecomingNoisy(true)
            .setSuppressPlaybackOnUnsuitableOutput(true)
            .setWakeMode(C.WAKE_MODE_LOCAL)
            .setSeekBackIncrementMs(15_000)
            .setSeekForwardIncrementMs(30_000)
            .build()
        exo.addListener(this)
        val controls = Controls()
        controls.addListener(WearUnsuitableOutputPlaybackSuppressionResolverListener(this))
        val open = PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
        session = MediaSession.Builder(this, controls).setCallback(Callback()).setSessionActivity(open).build()
        setMediaNotificationProvider(
            DefaultMediaNotificationProvider.Builder(this).build().apply { setSmallIcon(R.drawable.ic_stat_easypodcast) },
        )
        scope.launch {
            Store.library.collect { library ->
                val loaded = library.episodes.find { it.id == id }
                if (id != null && loaded == null) {
                    // The watch was signed in to another server.
                    starting?.cancel(false)
                    clear()
                } else if (loaded != null && !loaded.finished && !exo.isPlaying) {
                    follow(loaded)
                }
            }
        }
    }

    override fun onGetSession(controllerInfo: ControllerInfo): MediaSession? {
        val source = controllerInfo.connectionHints.getString(CONNECTION_HINT_KEY_CONTROLLER_INFO_TYPE)
        // A headset button starts the service, and the system crashes the app if nothing plays then.
        if (source == Intent.ACTION_MEDIA_BUTTON && id == null && library.playable.isEmpty()) return null
        return session
    }

    private inner class Callback : MediaSession.Callback {
        override fun onSetMediaItems(
            mediaSession: MediaSession,
            controller: ControllerInfo,
            mediaItems: List<MediaItem>,
            startIndex: Int,
            startPositionMs: Long,
        ) = load(library.playable.find { "${it.id}" == mediaItems.firstOrNull()?.mediaId })

        override fun onPlaybackResumption(mediaSession: MediaSession, controller: ControllerInfo, isForPlayback: Boolean) =
            load(library.playable.firstOrNull())

        private fun load(episode: Episode?): ListenableFuture<MediaItemsWithStartPosition> = Futures.immediateFuture(
            MediaItemsWithStartPosition(listOfNotNull(episode?.item()), 0, episode?.state?.positionMs ?: 0),
        )
    }

    private fun Episode.item(): MediaItem {
        val metadata = MediaMetadata.Builder().setTitle(title).setArtist(podcast).build()
        return MediaItem.Builder().setMediaId("$id").setUri(Uri.fromFile(Store.file(id))).setMediaMetadata(metadata).build()
    }

    /** What the app, headphones and the system control: ExoPlayer with the rules for starting and skipping. */
    private inner class Controls : ForwardingSimpleBasePlayer(exo) {
        override fun getState(): State {
            val state = super.getState()
            if (state.timeline.isEmpty) return state
            val skips = intArrayOf(
                COMMAND_SEEK_TO_PREVIOUS,
                COMMAND_SEEK_TO_PREVIOUS_MEDIA_ITEM,
                COMMAND_SEEK_TO_NEXT,
                COMMAND_SEEK_TO_NEXT_MEDIA_ITEM,
            )
            return state.buildUpon()
                .setAvailableCommands(state.availableCommands.buildUpon().addAll(*skips).build())
                .build()
        }

        override fun handleSetMediaItems(items: List<MediaItem>, startIndex: Int, startPositionMs: Long): ListenableFuture<*> {
            starting?.cancel(false)
            exo.pause()
            return super.handleSetMediaItems(items, startIndex, startPositionMs)
        }

        override fun handleSetPlayWhenReady(playWhenReady: Boolean): ListenableFuture<*> {
            if (!playWhenReady) {
                starting?.cancel(false)
                exo.pause()
            } else if (!exo.isPlaying && starting?.isDone != false) {
                val loaded = library.episodes.find { it.id == id }
                val shortPause = pausedAt?.let { SystemClock.elapsedRealtime() - it <= 30_000 } ?: false
                if (loaded == null || loaded.finished || !shortPause) {
                    return start(listOfNotNull(id) + library.playable.map { it.id })
                }
                play(loaded)
            }
            return Futures.immediateVoidFuture()
        }

        override fun handleStop() = handleSetPlayWhenReady(false)

        override fun handleSeek(mediaItemIndex: Int, positionMs: Long, seekCommand: Int): ListenableFuture<*> {
            val position = when (seekCommand) {
                COMMAND_SEEK_BACK, COMMAND_SEEK_TO_PREVIOUS, COMMAND_SEEK_TO_PREVIOUS_MEDIA_ITEM ->
                    exo.currentPosition - exo.seekBackIncrement
                COMMAND_SEEK_FORWARD, COMMAND_SEEK_TO_NEXT, COMMAND_SEEK_TO_NEXT_MEDIA_ITEM ->
                    exo.currentPosition + exo.seekForwardIncrement
                else -> positionMs
            }
            if (exo.duration > 0) {
                // A skip never reaches the end, which would finish the episode.
                exo.seekTo(position.coerceIn(0, exo.duration - 1))
                report()
            }
            return Futures.immediateVoidFuture()
        }
    }

    /** Plays the first of the episodes that is not finished, not even on another device. */
    private fun start(candidates: List<Long>): ListenableFuture<*> =
        scope.future {
            val episode = candidates.distinct().firstNotNullOfOrNull { unfinished(it) }
            if (episode == null) clear() else play(episode)
        }.also { starting = it }

    private suspend fun unfinished(candidate: Long): Episode? {
        Sync.freshState(candidate)
        return library.episodes.find { it.id == candidate && !it.finished && (it.bytes != null || candidate == id) }
    }

    private fun play(episode: Episode) {
        if (episode.id == id) follow(episode) else exo.setMediaItem(episode.item(), episode.state.positionMs)
        exo.prepare()
        exo.play()
    }

    /** Moves the loaded episode to where another device left it. */
    private fun follow(episode: Episode) {
        val position = episode.state.positionMs
        if (abs(exo.currentPosition - position) >= 1_000) {
            exo.seekTo(position)
            reportedPosition = position
        }
    }

    private fun clear() {
        exo.pause()
        exo.clearMediaItems()
    }

    override fun onMediaItemTransition(mediaItem: MediaItem?, reason: Int) {
        Store.loaded = id
        pausedAt = null
        reportedPosition = exo.currentPosition
        Downloads.cleanup()
        if (mediaItem != null) {
            // At ten seconds the episode becomes one in progress for the other devices.
            exo.createMessage { _, _ -> report() }.setLooper(mainLooper).setPosition(10_000).send()
        }
    }

    override fun onIsPlayingChanged(isPlaying: Boolean) {
        reports?.cancel()
        // A nested change can make the argument outdated.
        if (exo.isPlaying) {
            Store.playing = id
            pausedAt = null
            reports = scope.launch {
                while (true) {
                    delay(30_000)
                    report()
                }
            }
        } else if (Store.playing != null) {
            pausedAt = SystemClock.elapsedRealtime()
            report()
            Store.playing = null
        }
    }

    override fun onPlaybackSuppressionReasonChanged(reason: Int) {
        // After a call ExoPlayer would go on by itself, without asking the server even after a long time.
        if (reason == Player.PLAYBACK_SUPPRESSION_REASON_NONE && exo.playWhenReady && pausedAt != null) {
            exo.pause()
            session.player.play()
        }
    }

    override fun onPlaybackStateChanged(playbackState: Int) {
        if (playbackState != Player.STATE_ENDED || !exo.playWhenReady) return
        report(ended = true)
        exo.pause()
        // The finished episode stays loaded until the next one starts. With an empty player the service would
        // leave the foreground, and Android silences what starts in the background.
        start(library.queue.filter { next -> library.playable.any { it.id == next } })
    }

    private fun report(ended: Boolean = false) {
        val episode = id ?: return
        // When playback stops, the processor may fall asleep before the position is sent or the next episode starts.
        getSystemService(PowerManager::class.java)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "EasyPodcast:report")
            .acquire(10_000)
        val position = exo.currentPosition
        if (ended || position != reportedPosition) {
            reportedPosition = position
            val duration = exo.duration.takeIf { it > 0 }
            Store.update { library -> library.change(episode) { it.record(position, duration, ended) } }
        }
        Sync.report()
    }

    override fun onPlayerError(error: PlaybackException) {
        exo.pause()
        getSystemService(Vibrator::class.java).vibrate(
            VibrationEffect.createWaveform(longArrayOf(0, 60, 100, 60), -1),
            VibrationAttributes.createForUsage(VibrationAttributes.USAGE_MEDIA),
        )
        val episode = id ?: return
        if ((error as? ExoPlaybackException)?.type == ExoPlaybackException.TYPE_SOURCE) {
            Store.update { library -> Downloads.cleaned(library.change(episode) { it.copy(bytes = null) }) }
            Downloads.start()
        }
    }

    override fun onDestroy() {
        report()
        scope.cancel()
        exo.removeListener(this)
        session.player.release()
        session.release()
        Store.playing = null
        Store.loaded = null
        Downloads.cleanup()
        super.onDestroy()
    }
}
