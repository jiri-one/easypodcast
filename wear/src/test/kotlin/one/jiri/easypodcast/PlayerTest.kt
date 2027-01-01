package one.jiri.easypodcast

import android.content.Intent
import android.media.AudioManager
import android.os.Bundle
import android.os.Looper
import android.os.SystemClock
import android.os.VibratorManager
import android.view.KeyEvent
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.util.Util
import androidx.media3.session.MediaController
import androidx.media3.session.MediaSession.ControllerInfo
import androidx.media3.session.MediaSessionService.CONNECTION_HINT_KEY_CONTROLLER_INFO_TYPE
import androidx.work.WorkManager
import java.time.Duration
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import javax.sound.sampled.AudioFileFormat
import javax.sound.sampled.AudioFormat
import javax.sound.sampled.AudioInputStream
import javax.sound.sampled.AudioSystem
import kotlinx.serialization.json.jsonObject
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.android.controller.ServiceController
import org.robolectric.shadows.ShadowPowerManager
import org.robolectric.util.ReflectionHelpers

@RunWith(RobolectricTestRunner::class)
class PlayerTest {
    @get:Rule val server = FakeServer()
    private val states = ConcurrentHashMap<Long, EpisodeState>()
    private val posted = CopyOnWriteArrayList<EpisodeState>()
    private val main = shadowOf(Looper.getMainLooper())
    private lateinit var service: ServiceController<PlayerService>
    private lateinit var controller: MediaController
    private var destroyed = false
    private val player get() = service.get().session.player
    private val checks get() = server.calls.filter { it.startsWith("GET") }
    private fun saved(id: Long) = Store.library.value.episodes.single { it.id == id }.state

    @Before fun init() {
        server.answer = {
            if (requestMethod == "PUT") {
                reply("", 204)
            } else if (requestMethod == "POST") {
                val sent = json.parseToJsonElement(requestBody.reader().readText()).jsonObject.getValue("episodes")
                val batch = json.decodeFromString<List<EpisodeState>>(sent.toString())
                posted.addAll(batch)
                reply(json.encodeToString(Receipt(batch, emptyList())))
            } else position(states[requestURI.path.split('/')[3].toLong()])
        }
        server.install(episode(1), episode(2), episode(3))
        Store.directory.mkdirs()
        for (id in 1L..3L) silence(id, 60)
        service = Robolectric.buildService(PlayerService::class.java).create()
        val future = MediaController.Builder(Store.context, service.get().session.token).buildAsync()
        until { future.isDone }
        controller = future.get()
    }

    @After fun close() {
        if (destroyed) return
        destroyed = true
        if (::controller.isInitialized) controller.release()
        if (::service.isInitialized) service.destroy()
        main.idle()
    }

    private fun until(condition: () -> Boolean) {
        repeat(400) {
            main.idleFor(Duration.ofMillis(10))
            if (condition()) return
            Thread.sleep(5)
        }
        fail("Timed out at ${player.currentMediaItem?.mediaId}, state ${player.playbackState}, " +
            "ready ${player.playWhenReady}, suppression ${player.playbackSuppressionReason}, " +
            "position ${player.currentPosition}, error ${player.playerError}, calls ${server.calls}")
    }

    private fun tap(id: Long) {
        controller.setMediaItem(MediaItem.Builder().setMediaId(id.toString()).build())
        controller.prepare()
        controller.play()
    }

    private fun answerSlowly() {
        val answer = server.answer
        server.answer = {
            Thread.sleep(200)
            answer()
        }
    }

    private fun startAndPause() {
        tap(1)
        until { Store.playing == 1L && player.duration > 0 }
        player.pause()
        until { !player.playWhenReady }
    }

    @Test fun startsAtANewerServerPosition() {
        states[1] = episode(1, positionMs = 12_000, minute = 1).state
        tap(1)
        until { Store.playing == 1L && player.duration > 0 }
        assertEquals(60_000L, player.duration)
        assertTrue(player.currentPosition in 12_000..12_999)
        assertEquals("Díl 1", player.mediaMetadata.title)
        assertEquals("Ukázkový pořad", player.mediaMetadata.artist)
        assertEquals(listOf("GET /api/episodes/1/state"), checks)
    }

    @Test fun skipsATappedEpisodeFinishedElsewhere() {
        startAndPause()
        states[2] = episode(2, status = "played", minute = 1).state
        tap(2)
        until { Store.playing == 1L }
        assertEquals("1", player.currentMediaItem?.mediaId)
        assertEquals(listOf(1, 2, 1).map { "GET /api/episodes/$it/state" }, checks)
        assertFalse(Store.file(2).exists())
    }

    @Test fun emptyPlayerResumesThroughTheSession() {
        states[1] = episode(1, status = "dismissed", minute = 10).state
        controller.play()
        until { Store.playing == 2L }
        assertEquals("2", player.currentMediaItem?.mediaId)
        assertEquals(listOf("GET /api/episodes/1/state", "GET /api/episodes/2/state"), checks)
    }

    @Test fun longPauseUsesTheServerBeforeResuming() {
        startAndPause()
        main.idleFor(Duration.ofSeconds(31))
        states[1] = episode(1, positionMs = 23_000, minute = 100).state
        player.play()
        assertTrue(player.playWhenReady)
        until { Store.playing == 1L }
        assertEquals(2, checks.size)
        assertTrue(player.currentPosition in 23_000..23_999)
    }

    @Test fun shortPauseResumesLocally() {
        startAndPause()
        val paused = player.currentPosition
        main.idleFor(Duration.ofSeconds(29))
        states[1] = episode(1, status = "played", minute = 100).state
        player.play()
        until { Store.playing == 1L }
        assertEquals(1, checks.size)
        assertTrue(player.currentPosition in paused..paused + 999)
    }

    @Test fun aPausedEpisodeFollowsAnotherDeviceSoThatSkippingDoesNotReturn() {
        startAndPause()
        Store.update { it.change(1) { episode(1, positionMs = 20_000, minute = 100) } }
        until { player.currentPosition == 20_000L }
        assertEquals(20_000L, saved(1).positionMs)
        player.seekForward()
        main.idle()
        assertEquals(50_000L, saved(1).positionMs)
    }

    @Test fun skipsAfterALongPauseCountFromTheNewestPosition() {
        startAndPause()
        main.idleFor(Duration.ofSeconds(31))
        states[1] = episode(1, positionMs = 20_000, minute = 100).state
        player.seekForward()
        player.seekBack()
        until { saved(1).positionMs == 35_000L }
        assertEquals(35_000L, player.currentPosition)
        assertEquals(2, checks.size)
        assertFalse(player.playWhenReady)
    }

    @Test fun aSkipDuringTheCheckBeforePlaybackCountsFromTheNewestPosition() {
        startAndPause()
        main.idleFor(Duration.ofSeconds(31))
        states[1] = episode(1, positionMs = 20_000, minute = 100).state
        player.play()
        player.seekBack()
        until { Store.playing == 1L && saved(1).positionMs < 20_000 }
        assertTrue(player.currentPosition in 5_000..5_999)
        assertEquals(2, checks.size)
    }

    @Test fun aSkipDoesNotReviveAnEpisodeFinishedElsewhere() {
        startAndPause()
        main.idleFor(Duration.ofSeconds(31))
        val paused = player.currentPosition
        states[1] = episode(1, status = "played", minute = 100).state
        player.seekForward()
        until { saved(1).finished && player.currentPosition == paused }
        player.play()
        until { Store.playing == 2L }
        assertTrue(posted.none { it.updatedAt > at(100) })
    }

    @Test fun nothingMovesTheEpisodeThatPlays() {
        tap(1)
        until { Store.playing == 1L && player.currentPosition > 2_000 }
        Store.update { it.copy(queue = listOf(2)) }
        player.play()
        main.idle()
        assertTrue(player.currentPosition > 2_000)
        player.seekForward()
        main.idle()
        assertTrue(player.currentPosition > 32_000)
        assertEquals(1, checks.size)
    }

    @Test fun aWaitingSkipDoesNotMoveTheNextEpisode() {
        startAndPause()
        main.idleFor(Duration.ofSeconds(31))
        answerSlowly()
        player.seekForward()
        tap(2)
        until { Store.playing == 2L }
        assertTrue(player.currentPosition < 1_000)
        assertEquals(0L, saved(2).positionMs)
    }

    @Test fun anotherServerStopsTheEpisode() {
        tap(1)
        until { Store.playing == 1L }
        Store.update { Library(server.session.copy(serverId = "other")) }
        until { player.currentMediaItem == null }
        assertFalse(player.playWhenReady)
    }

    @Test fun aHeadsetButtonOpensTheSessionOnlyWithSomethingToPlay() {
        val hints = Bundle().apply { putString(CONNECTION_HINT_KEY_CONTROLLER_INFO_TYPE, Intent.ACTION_MEDIA_BUTTON) }
        val button = ControllerInfo.createTestOnlyControllerInfo("system", 1, 1, 1, 1, true, hints, true)
        assertNotNull(service.get().onGetSession(button))
        Store.update { it.copy(episodes = emptyList()) }
        assertNull(service.get().onGetSession(button))
    }

    @Test fun aHeadsetButtonStartsTheFirstPickWithTheAppClosed() {
        Store.update { it.copy(picked = listOf(3, 2)) }
        val play = Intent(Intent.ACTION_MEDIA_BUTTON)
            .putExtra(Intent.EXTRA_KEY_EVENT, KeyEvent(KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_MEDIA_PLAY))
        service.get().onStartCommand(play, 0, 1)
        until { Store.playing == 3L }
        assertEquals(3L, Store.library.value.lastPlayed)
        assertEquals(listOf("GET /api/episodes/3/state"), checks)
    }

    @Test fun playingHerePutsAnEpisodeInProgressAheadOfPicks() {
        Store.update { it.copy(picked = listOf(3)).change(2) { episode(2, positionMs = 10_000) } }
        tap(2)
        until { Store.playing == 2L }
        player.pause()
        assertEquals(2L, Store.library.value.playable.first().id)
    }

    @Test fun pauseCancelsTheOutstandingCheck() {
        startAndPause()
        main.idleFor(Duration.ofSeconds(31))
        val checking = CountDownLatch(1)
        val release = CountDownLatch(1)
        server.answer = {
            checking.countDown()
            release.await(3, TimeUnit.SECONDS)
            position(episode(1, positionMs = 20_000, minute = 300).state)
        }
        player.play()
        assertTrue(player.playWhenReady)
        until { checking.count == 0L }
        player.pause()
        assertFalse(player.playWhenReady)
        release.countDown()
        Thread.sleep(100)
        main.idle()
        assertFalse(player.playWhenReady)
        assertNull(Store.playing)
        assertTrue(saved(1).positionMs < 20_000)
    }

    @Test fun allSkipCommandsStopBeforeTheEndAndReportMeasuredDuration() {
        startAndPause()
        fun positionAfter(skip: Player.() -> Unit): Long {
            player.skip()
            main.idle()
            return player.currentPosition
        }
        assertEquals(0L, positionAfter { seekBack() })
        assertEquals(30_000L, positionAfter { seekToNext() })
        assertEquals(59_999L, positionAfter { seekToNextMediaItem() })
        assertEquals(59_999L, saved(1).positionMs)
        assertEquals(60_000L, saved(1).durationMs)
        assertEquals(44_999L, positionAfter { seekToPrevious() })
        assertEquals(29_999L, positionAfter { seekToPreviousMediaItem() })
        assertEquals(59_999L, positionAfter { seekForward() })
        assertEquals("", saved(1).status)
        until { posted.any { it.positionMs == 59_999L } }
    }

    @Test fun autoPauseReportsThePosition() {
        tap(1)
        until { Store.playing == 1L && player.currentPosition > 0 }
        Store.context.sendBroadcast(Intent(AudioManager.ACTION_AUDIO_BECOMING_NOISY))
        until { !player.playWhenReady && posted.isNotEmpty() }
        assertNull(Store.playing)
        assertEquals(player.currentPosition, saved(1).positionMs)
        assertEquals(saved(1), posted.last())
        assertTrue("The processor may sleep before the position is sent", ShadowPowerManager.getLatestWakeLock().isHeld)
    }

    @Test fun theEndAdvancesInQueueOrder() {
        Store.update {
            it.copy(queue = listOf(3, 2)).change(2) { episode(2, positionMs = 20_000) }.change(3) { episode(3, positionMs = 5_000) }
        }
        silence(1, 1)
        val loaded = mutableListOf<String?>()
        player.addListener(object : Player.Listener {
            override fun onMediaItemTransition(mediaItem: MediaItem?, reason: Int) {
                loaded += mediaItem?.mediaId
            }
        })
        tap(1)
        until { Store.playing == 3L && posted.any { it.episodeId == 1L && it.status == "played" } }
        assertFalse(Store.file(1).exists())
        assertEquals(0L, posted.last { it.episodeId == 1L }.positionMs)
        // An empty player in between would take the service out of the foreground.
        assertEquals(listOf("1", "3"), loaded)
        assertTrue(player.currentPosition >= 5_000)
    }

    @Test fun theEndContinuesWithPicksInListOrderBeforeTheQueue() {
        Store.update { it.copy(picked = listOf(2, 3)).change(3) { episode(3, positionMs = 10_000) } }
        silence(1, 1)
        tap(1)
        until { Store.playing == 3L }
        assertEquals(3L, Store.library.value.lastPlayed)
        assertEquals(listOf("GET /api/episodes/1/state", "GET /api/episodes/3/state"), checks)
    }

    @Test fun theEndSkipsMissingPicksAndDoesNotRestartTheFinishedOne() {
        Store.update { it.copy(picked = listOf(1, 3)).change(3) { episode(3, bytes = null) } }
        silence(1, 1)
        tap(1)
        until { Store.playing == 2L }
        assertEquals(listOf("GET /api/episodes/1/state", "GET /api/episodes/2/state"), checks)
    }

    @Test fun theLastEpisodeClearsThePlayer() {
        Store.update { it.copy(queue = listOf(1)) }
        silence(1, 1)
        tap(1)
        until { posted.any { it.status == "played" } && player.currentMediaItem == null }
        main.idleFor(Duration.ofSeconds(31))
        assertFalse(Store.file(1).exists())
        assertNull(Store.loaded)
        assertEquals("played", posted.last().status)
        assertEquals(0L, posted.last().positionMs)
    }

    @Test fun anEpisodePausedAtItsVeryEndIsPlayed() {
        startAndPause()
        service.get().onPlaybackStateChanged(Player.STATE_ENDED)
        assertEquals("played", saved(1).status)
        assertFalse(Store.file(1).exists())
        until { Store.library.value.reported == setOf(2L, 3L) }
        player.play()
        until { Store.playing == 2L }
    }

    @Test fun aBrokenFileVibratesAndPlayMovesOn() {
        Store.file(1).writeText("not audio")
        tap(1)
        until { player.playerError != null }
        assertEquals("1", player.currentMediaItem?.mediaId)
        assertFalse(player.playWhenReady)
        assertEquals(listOf(1L), Store.library.value.missing)
        val vibrator = Store.context.getSystemService(VibratorManager::class.java).defaultVibrator
        assertArrayEquals(longArrayOf(0, 60, 100, 60), shadowOf(vibrator).pattern)
        assertFalse(Store.file(1).exists())
        val work = WorkManager.getInstance(Store.context)
        assertEquals(1, work.getWorkInfosForUniqueWork("refresh").get().size)
        until { "GET /api/state" in server.calls }
        var failures = 0
        player.addListener(object : Player.Listener {
            override fun onPlayerError(error: PlaybackException) {
                failures++
            }
        })
        answerSlowly()
        Util.handlePlayButtonAction(controller)
        until { Store.playing == 2L }
        assertEquals(0, failures)
    }

    @Test fun reportsAtTenAndThirtySecondsOfPlayback() {
        tap(1)
        until { Store.playing == 1L }
        val started = SystemClock.elapsedRealtime()
        fun playUntil(seconds: Int) {
            while (SystemClock.elapsedRealtime() - started < seconds * 1_000L) {
                main.idleFor(Duration.ofMillis(100))
                Thread.sleep(3)
            }
        }
        playUntil(8)
        assertTrue(posted.isEmpty())
        playUntil(12)
        assertEquals(1, posted.size)
        assertTrue("Threshold at ${posted.first().positionMs}", posted.first().positionMs in 10_000..11_999)
        playUntil(29)
        assertEquals(1, posted.size)
        playUntil(31)
        assertEquals(2, posted.size)
        assertTrue("Periodic at ${posted.last().positionMs}", posted.last().positionMs in 28_000..31_999)
        assertTrue(posted.last().updatedAt > posted.first().updatedAt)
        assertEquals(60_000L, posted.last().durationMs)
    }

    @Test fun replacementAndServiceShutdownReportTheLastPosition() {
        tap(1)
        until { Store.playing == 1L && player.currentPosition > 0 }
        tap(2)
        until { Store.playing == 2L && player.currentPosition > 0 && posted.any { it.episodeId == 1L } }
        assertTrue(saved(1).positionMs > 0)
        val last = player.currentPosition
        close()
        assertTrue(saved(2).positionMs >= last)
        assertNull(Store.loaded)
    }

    @Test fun ignoresSubsecondDriftOnResume() {
        startAndPause()
        val original = player.currentPosition
        main.idleFor(Duration.ofSeconds(31))
        states[1] = episode(1, positionMs = original + 800, minute = 300).state
        player.play()
        until { Store.playing == 1L }
        assertEquals(original + 800, saved(1).positionMs)
        assertTrue(player.currentPosition < original + 800)
    }

    @Test fun aLongCallUsesTheServerBeforeResuming() {
        tap(1)
        until { Store.playing == 1L && player.duration > 0 }
        val audio = shadowOf(Store.context.getSystemService(AudioManager::class.java))
        val focus = ReflectionHelpers.callInstanceMethod<AudioManager.OnAudioFocusChangeListener>(
            audio.lastAudioFocusRequest.audioFocusRequest, "getOnAudioFocusChangeListener",
        )
        focus.onAudioFocusChange(AudioManager.AUDIOFOCUS_LOSS_TRANSIENT)
        until { Store.playing == null }
        main.idleFor(Duration.ofSeconds(31))
        states[1] = episode(1, positionMs = 23_000, minute = 100).state
        focus.onAudioFocusChange(AudioManager.AUDIOFOCUS_GAIN)
        until { Store.playing == 1L }
        assertEquals(2, checks.size)
        assertTrue(player.currentPosition in 23_000..23_999)
    }
}

private fun silence(id: Long, seconds: Int) {
    val format = AudioFormat(8_000f, 16, 1, true, false)
    val sound = AudioInputStream(ByteArray(16_000 * seconds).inputStream(), format, 8_000L * seconds)
    AudioSystem.write(sound, AudioFileFormat.Type.WAVE, Store.file(id))
}
