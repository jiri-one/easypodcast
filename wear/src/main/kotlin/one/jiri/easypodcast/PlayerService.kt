package one.jiri.easypodcast

import android.app.PendingIntent
import android.content.Intent
import android.net.Uri
import android.os.PowerManager
import android.os.SystemClock
import android.os.VibrationAttributes
import android.os.VibrationEffect
import android.os.VibratorManager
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

private const val BACK = 15_000L
private const val FORWARD = 30_000L

class PlayerService : MediaSessionService(), Player.Listener {
    private val scope = MainScope()
    private lateinit var exo: ExoPlayer
    internal lateinit var session: MediaSession
        private set
    private lateinit var advancing: PowerManager.WakeLock
    private var starting: ListenableFuture<*>? = null
    private var reports: Job? = null
    private var pausedAt: Long? = null
    private var lastPosition = 0L
    private val library get() = Store.library.value
    private val id get() = exo.currentMediaItem?.mediaId?.toLongOrNull()

    override fun onCreate() {
        super.onCreate()
        val manager = getSystemService(PowerManager::class.java)
        advancing = manager.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "EasyPodcast:advance")
        advancing.setReferenceCounted(false)
        val audio = AudioAttributes.Builder().setUsage(C.USAGE_MEDIA).setContentType(C.AUDIO_CONTENT_TYPE_SPEECH).build()
        val extractors = DefaultExtractorsFactory().setConstantBitrateSeekingEnabled(true)
        exo = ExoPlayer.Builder(this)
            .setMediaSourceFactory(DefaultMediaSourceFactory(this, extractors))
            .setAudioAttributes(audio, true)
            .setHandleAudioBecomingNoisy(true)
            .setSuppressPlaybackOnUnsuitableOutput(true)
            .setWakeMode(C.WAKE_MODE_LOCAL)
            .setSeekBackIncrementMs(BACK)
            .setSeekForwardIncrementMs(FORWARD)
            .build()
        exo.addListener(this)
        val controls = Controls()
        controls.addListener(WearUnsuitableOutputPlaybackSuppressionResolverListener(this))
        val open = PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
        session = MediaSession.Builder(this, controls)
            .setCallback(Callback())
            .setSessionActivity(open)
            .build()
        val notifications = DefaultMediaNotificationProvider.Builder(this).build()
        notifications.setSmallIcon(R.drawable.ic_stat_easypodcast)
        setMediaNotificationProvider(notifications)
        scope.launch {
            Store.library.collect {
                val item = exo.currentMediaItem ?: return@collect
                if (item.localConfiguration?.tag != it.session?.serverId) {
                    cancelStart()
                    clear()
                }
            }
        }
    }

    override fun onGetSession(controllerInfo: ControllerInfo): MediaSession? {
        val button = controllerInfo.connectionHints.getString(CONNECTION_HINT_KEY_CONTROLLER_INFO_TYPE)
        if (button == Intent.ACTION_MEDIA_BUTTON && id == null && library.playable.isEmpty()) return null
        return session
    }

    private fun Episode.item() = MediaItem.Builder()
        .setMediaId(id.toString())
        .setUri(Uri.fromFile(Store.file(id)))
        .setTag(library.session?.serverId)
        .setMediaMetadata(MediaMetadata.Builder().setTitle(title).setArtist(podcast).setAlbumTitle(podcast).build())
        .build()

    private inner class Callback : MediaSession.Callback {
        override fun onSetMediaItems(
            mediaSession: MediaSession,
            controller: ControllerInfo,
            mediaItems: List<MediaItem>,
            startIndex: Int,
            startPositionMs: Long,
        ): ListenableFuture<MediaItemsWithStartPosition> {
            val tapped = mediaItems.singleOrNull()?.mediaId?.toLongOrNull()
            return resolve(library.playable.find { it.id == tapped } ?: library.playable.firstOrNull())
        }

        override fun onPlaybackResumption(mediaSession: MediaSession, controller: ControllerInfo, isForPlayback: Boolean) =
            resolve(library.playable.firstOrNull())

        private fun resolve(episode: Episode?): ListenableFuture<MediaItemsWithStartPosition> {
            val start = if (episode == null) {
                MediaItemsWithStartPosition(emptyList(), C.INDEX_UNSET, C.TIME_UNSET)
            } else {
                MediaItemsWithStartPosition(listOf(episode.item()), 0, episode.state.positionMs)
            }
            return Futures.immediateFuture(start)
        }
    }

    private inner class Controls : ForwardingSimpleBasePlayer(exo) {
        override fun getState(): State {
            val state = super.getState()
            if (state.timeline.isEmpty) return state
            val commands = state.availableCommands.buildUpon()
                .addAll(COMMAND_SEEK_TO_PREVIOUS, COMMAND_SEEK_TO_NEXT,
                    COMMAND_SEEK_TO_PREVIOUS_MEDIA_ITEM, COMMAND_SEEK_TO_NEXT_MEDIA_ITEM)
                .remove(COMMAND_SEEK_IN_CURRENT_MEDIA_ITEM)
                .build()
            return state.buildUpon().setAvailableCommands(commands).build()
        }

        override fun handleSetMediaItems(items: List<MediaItem>, startIndex: Int, startPositionMs: Long): ListenableFuture<*> {
            cancelStart()
            exo.pause()
            return super.handleSetMediaItems(items, startIndex, startPositionMs)
        }

        override fun handleSetPlayWhenReady(playWhenReady: Boolean): ListenableFuture<*> {
            if (!playWhenReady) {
                cancelStart()
                return super.handleSetPlayWhenReady(false)
            }
            if (starting?.isDone == false || exo.isPlaying) return Futures.immediateVoidFuture()
            val paused = pausedAt
            val loaded = library.episodes.find { it.id == id }
            if (paused != null && SystemClock.elapsedRealtime() - paused <= 30_000 && loaded?.finished == false) {
                play(loaded)
                return Futures.immediateVoidFuture()
            }
            val candidates = listOfNotNull(id) + library.playable.map { it.id }
            return start(candidates, resuming = paused != null)
        }

        override fun handleStop(): ListenableFuture<*> {
            cancelStart()
            exo.pause()
            return super.handleStop()
        }

        override fun handleSeek(mediaItemIndex: Int, positionMs: Long, seekCommand: Int): ListenableFuture<*> {
            val delta = when (seekCommand) {
                COMMAND_SEEK_BACK, COMMAND_SEEK_TO_PREVIOUS, COMMAND_SEEK_TO_PREVIOUS_MEDIA_ITEM -> -BACK
                COMMAND_SEEK_FORWARD, COMMAND_SEEK_TO_NEXT, COMMAND_SEEK_TO_NEXT_MEDIA_ITEM -> FORWARD
                else -> return super.handleSeek(mediaItemIndex, positionMs, seekCommand)
            }
            val duration = exo.duration
            if (duration > 0) {
                exo.seekTo((exo.currentPosition + delta).coerceIn(0L, duration - 1))
                report()
            }
            return Futures.immediateVoidFuture()
        }
    }

    private fun cancelStart() {
        starting?.cancel(false)
        releaseLock()
    }

    private fun start(candidates: List<Long>, resuming: Boolean = false): ListenableFuture<*> {
        val server = library.session?.serverId
        return scope.future {
            val episode = choose(candidates)
            if (episode == null || server != library.session?.serverId) clear()
            else play(episode, resuming)
        }.also { starting = it }
    }

    private suspend fun choose(candidates: List<Long>): Episode? {
        for (candidate in candidates.distinct()) {
            if (candidate != id && library.playable.none { it.id == candidate }) continue
            Sync.freshState(candidate)
            val episode = library.episodes.find { it.id == candidate } ?: continue
            if (!episode.finished && (episode.bytes != null || id == candidate)) return episode
        }
        return null
    }

    private fun play(episode: Episode, resuming: Boolean = true) {
        val position = episode.state.positionMs
        if (episode.id != id) {
            exo.setMediaItem(episode.item(), position)
        } else if (abs(exo.currentPosition - position) >= (if (resuming) 1_000 else 1)) {
            exo.seekTo(position)
        }
        lastPosition = exo.currentPosition
        pausedAt = null
        if (exo.playbackState == Player.STATE_IDLE) exo.prepare()
        exo.play()
    }

    override fun onMediaItemTransition(mediaItem: MediaItem?, reason: Int) {
        Store.loaded = id
        pausedAt = null
        lastPosition = exo.currentPosition
        if (mediaItem != null) {
            exo.createMessage { _, _ ->
                if (exo.currentMediaItem == mediaItem && exo.isPlaying) report()
            }.setLooper(exo.applicationLooper).setPosition(10_000).send()
        }
        Downloads.cleanup()
    }

    override fun onPlayWhenReadyChanged(playWhenReady: Boolean, reason: Int) {
        if (!playWhenReady) paused()
    }

    override fun onPlaybackSuppressionReasonChanged(reason: Int) {
        if (reason != Player.PLAYBACK_SUPPRESSION_REASON_NONE) {
            paused()
        } else if (exo.playWhenReady && pausedAt != null) {
            exo.pause()
            session.player.play()
        }
    }

    private fun paused() {
        if (id == null) return
        if (Store.playing == id && pausedAt == null) pausedAt = SystemClock.elapsedRealtime()
        report()
        Store.playing = null
    }

    override fun onIsPlayingChanged(isPlaying: Boolean) {
        reports?.cancel()
        if (!exo.isPlaying) return
        Store.playing = id
        pausedAt = null
        releaseLock()
        reports = scope.launch {
            while (true) {
                delay(30_000)
                report()
            }
        }
    }

    private fun report(ended: Boolean = false) {
        val episode = id ?: return
        val position = exo.currentPosition
        if (ended || position != lastPosition) {
            val duration = exo.duration.takeIf { it > 0 }
            Store.update { current ->
                if (episode != Store.loaded) current
                else current.change(episode) { it.record(position, duration, ended) }
            }
            lastPosition = position
        }
        if (library.episodes.any { it.unsent }) Sync.report()
    }

    override fun onPlaybackStateChanged(playbackState: Int) {
        if (playbackState != Player.STATE_ENDED || id == null || !exo.playWhenReady) return
        advancing.acquire(15_000)
        report(ended = true)
        exo.pause()
        exo.clearMediaItems()
        start(library.queue)
    }

    private fun clear() {
        exo.pause()
        exo.clearMediaItems()
        releaseLock()
    }

    private fun releaseLock() {
        if (advancing.isHeld) advancing.release()
    }

    override fun onPlayerError(error: PlaybackException) {
        cancelStart()
        exo.pause()
        val vibrator = getSystemService(VibratorManager::class.java).defaultVibrator
        vibrator.vibrate(
            VibrationEffect.createWaveform(longArrayOf(0, 60, 100, 60), -1),
            VibrationAttributes.createForUsage(VibrationAttributes.USAGE_MEDIA),
        )
        val episode = id ?: return
        val sourceFailed = error is ExoPlaybackException && error.type == ExoPlaybackException.TYPE_SOURCE
        if (sourceFailed || !Store.file(episode).canRead()) {
            Store.update { current ->
                if (Store.loaded != episode) return@update current
                Store.file(episode).delete()
                current.change(episode) { it.copy(bytes = null) }
            }
            Downloads.start(this)
        }
    }

    override fun onDestroy() {
        report()
        scope.cancel()
        releaseLock()
        exo.removeListener(this)
        session.player.release()
        session.release()
        Store.playing = null
        Store.loaded = null
        Downloads.cleanup()
        super.onDestroy()
    }
}
