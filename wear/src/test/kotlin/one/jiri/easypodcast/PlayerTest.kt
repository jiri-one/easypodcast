package one.jiri.easypodcast

import android.content.Intent
import android.media.AudioManager
import android.os.Looper
import android.os.SystemClock
import android.os.VibratorManager
import androidx.media3.common.MediaItem
import androidx.media3.common.Player
import androidx.media3.session.MediaController
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.time.Duration
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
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
            if (requestMethod == "POST") {
                val sent = json.parseToJsonElement(requestBody.reader().readText()).jsonObject.getValue("episodes")
                val batch = json.decodeFromString<List<EpisodeState>>(sent.toString())
                posted.addAll(batch)
                reply(json.encodeToString(Receipt(batch, emptyList())))
            } else position(states[requestURI.path.split('/')[3].toLong()])
        }
        server.install(episode(1), episode(2), episode(3))
        Store.directory.mkdirs()
        for (id in 1L..3L) Store.file(id).writeBytes(silence(60))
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
        states[2] = episode(2, status = "played", minute = 1).state
        tap(2)
        until { Store.playing == 1L }
        assertEquals("1", player.currentMediaItem?.mediaId)
        assertEquals(listOf("GET /api/episodes/2/state", "GET /api/episodes/1/state"), checks)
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
        assertEquals(50_000L, saved(1).positionMs)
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
        player.seekBack()
        assertEquals(0L, player.currentPosition)
        player.seekToNext()
        assertEquals(30_000L, player.currentPosition)
        player.seekToNextMediaItem()
        assertEquals(59_999L, player.currentPosition)
        assertEquals(59_999L, saved(1).positionMs)
        assertEquals(60_000L, saved(1).durationMs)
        player.seekToPrevious()
        assertEquals(44_999L, player.currentPosition)
        player.seekToPreviousMediaItem()
        assertEquals(29_999L, player.currentPosition)
        player.seekForward()
        assertEquals(59_999L, player.currentPosition)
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
    }

    @Test fun theEndAdvancesInQueueOrder() {
        Store.update { it.copy(queue = listOf(3, 2)).change(2) { episode(2, positionMs = 20_000) } }
        Store.file(1).writeBytes(silence(1))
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
    }

    @Test fun theLastEpisodeClearsThePlayer() {
        Store.update { it.copy(queue = listOf(1)) }
        Store.file(1).writeBytes(silence(1))
        tap(1)
        until { posted.any { it.status == "played" } && player.currentMediaItem == null }
        main.idleFor(Duration.ofSeconds(31))
        assertFalse(Store.file(1).exists())
        assertNull(Store.loaded)
        assertEquals("played", posted.last().status)
        assertEquals(0L, posted.last().positionMs)
    }

    @Test fun missingFileVibratesStaysLoadedAndCanBeReplaced() {
        Store.file(1).delete()
        tap(1)
        until { player.playerError != null }
        assertEquals("1", player.currentMediaItem?.mediaId)
        assertFalse(player.playWhenReady)
        assertEquals(listOf(1L), Store.library.value.missing)
        val vibrator = Store.context.getSystemService(VibratorManager::class.java).defaultVibrator
        assertArrayEquals(longArrayOf(0, 60, 100, 60), shadowOf(vibrator).pattern)
        Store.file(1).writeBytes(silence(60))
        player.play()
        until { Store.playing == 1L }
        assertNull(player.playerError)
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

    @Test fun aLongPauseCanFinishElsewhere() {
        startAndPause()
        main.idleFor(Duration.ofSeconds(31))
        states[1] = episode(1, status = "played", minute = 300).state
        controller.play()
        until { Store.playing == 2L }
        assertFalse(Store.file(1).exists())
        assertEquals("2", player.currentMediaItem?.mediaId)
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

    @Test fun directPlayContinuesWithNothingLoaded() {
        player.play()
        until { Store.playing == 1L }
        assertEquals("1", player.currentMediaItem?.mediaId)
        assertEquals(listOf("GET /api/episodes/1/state"), checks)
    }
}

private fun silence(seconds: Int): ByteArray {
    val size = 16_000 * seconds
    return ByteBuffer.allocate(44 + size).order(ByteOrder.LITTLE_ENDIAN).apply {
        put("RIFF".toByteArray())
        putInt(size + 36)
        put("WAVEfmt ".toByteArray())
        putInt(16)
        putShort(1)
        putShort(1)
        putInt(8_000)
        putInt(16_000)
        putShort(2)
        putShort(16)
        put("data".toByteArray())
        putInt(size)
    }.array()
}
