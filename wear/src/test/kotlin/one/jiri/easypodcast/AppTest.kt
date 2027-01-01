package one.jiri.easypodcast

import android.media.AudioManager
import android.os.Looper
import androidx.activity.ComponentActivity
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.getUnclippedBoundsInRoot
import androidx.compose.ui.test.hasScrollToIndexAction
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performRotaryScrollInput
import androidx.compose.ui.test.performScrollToIndex
import androidx.lifecycle.Lifecycle
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.SimpleBasePlayer
import androidx.media3.common.util.Util
import androidx.wear.compose.material3.AppScaffold
import com.google.common.util.concurrent.Futures
import com.google.common.util.concurrent.ListenableFuture
import one.jiri.easypodcast.ui.WatchTheme
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(qualifiers = "w227dp-h227dp-round-watch-xhdpi")
class AppTest {
    private val player = FakePlayer()
    private var ambient by mutableStateOf(false)

    @get:Rule
    val compose = createAndroidComposeRule<ComponentActivity>()

    @Before
    fun show() {
        Store.update { signedIn.copy(queue = listOf(2), episodes = listOf(episode(1, positionMs = 11 * MINUTE), episode(2))) }
        compose.setContent {
            WatchTheme(ambient) {
                AppScaffold { App(ambient, player) }
            }
        }
    }

    private fun tap(text: String) = compose.onNodeWithText(text).performClick()

    private fun button(name: String) = compose.onNodeWithContentDescription(name)

    private fun assertShown(text: String) = compose.onNodeWithText(text, substring = true).assertIsDisplayed()

    private fun goBack() {
        compose.waitForIdle()
        compose.runOnUiThread { compose.activity.onBackPressedDispatcher.onBackPressed() }
    }

    @Test
    fun aTapPlaysFromTheSavedPositionAndTheButtonPauses() {
        tap("Díl 1")
        assertEquals("1", player.currentMediaItem?.mediaId)
        assertEquals(11 * MINUTE, player.currentPosition)
        assertShown("34 min left")
        button("Pause").performClick()
        assertFalse(player.playWhenReady)
        button("Play").performClick()
        assertTrue(player.playWhenReady)
    }

    @Test
    fun backOpensTheListAndPlaybackGoesOn() {
        tap("Díl 1")
        goBack()
        assertShown("Díl 2")
        assertTrue(player.playWhenReady)
        tap("Díl 1")
        button("Pause").assertIsDisplayed()
        assertEquals(1, player.timesLoaded)
    }

    @Test
    fun theListReturnsWhenNothingIsLeftToPlay() {
        tap("Díl 1")
        compose.runOnUiThread { player.clearMediaItems() }
        assertShown("Díl 2")
    }

    @Test
    fun aNewOrderDoesNotHideTheFirstEpisode() {
        fun top(title: String) = compose.onNodeWithText(title).getUnclippedBoundsInRoot().top
        val first = top("Díl 1")
        Store.update { it.change(2) { episode(2, positionMs = 11 * MINUTE, minute = 5) } }
        assertEquals(first, top("Díl 2"))
    }

    @Test
    fun theListScrollsPastThreePicksToTheQueue() {
        Store.update {
            it.copy(picked = listOf(1, 3, 4, 5), episodes = (1L..5L).map { id -> episode(id) })
        }
        compose.onNode(hasScrollToIndexAction()).performScrollToIndex(4)
        tap("Díl 2")
        assertEquals("2", player.currentMediaItem?.mediaId)
    }

    @Test
    fun theDimmedScreenShowsTheEndOfPlaybackOrWhatIsLeft() {
        tap("Díl 1")
        ambient = true
        assertShown("until")
        compose.runOnUiThread { player.pause() }
        assertShown("34 min left")
        button("Play").assertDoesNotExist()
    }

    @OptIn(ExperimentalTestApi::class)
    @Test
    fun theBezelChangesTheVolume() {
        tap("Díl 1")
        val audio = compose.activity.getSystemService(AudioManager::class.java)
        audio.setStreamVolume(AudioManager.STREAM_MUSIC, 5, 0)
        compose.onRoot().performRotaryScrollInput { rotateToScrollVertically(1f) }
        assertShown("volume 40%")
        compose.onRoot().performRotaryScrollInput { rotateToScrollVertically(-1f) }
        assertShown("volume 33%")
        compose.mainClock.advanceTimeBy(2500)
        assertShown("min left")
    }

    @Test
    fun aProblemReplacesTheTime() {
        tap("Díl 1")
        player.change { setPlaybackSuppressionReason(Player.PLAYBACK_SUPPRESSION_REASON_UNSUITABLE_AUDIO_OUTPUT) }
        assertShown("Connect headphones")
        player.change {
            setPlaybackSuppressionReason(Player.PLAYBACK_SUPPRESSION_REASON_NONE)
            setPlaybackState(Player.STATE_IDLE)
            setPlayerError(PlaybackException("", null, PlaybackException.ERROR_CODE_IO_FILE_NOT_FOUND))
        }
        assertShown("Playback failed")
    }

    @Test
    fun aHiddenScreenDoesNotAskForThePosition() {
        tap("Díl 1")
        var asked = 0
        player.change { setContentPositionMs { 11 * MINUTE.also { asked++ } } }
        fun askedIn(state: Lifecycle.State): Int {
            compose.activityRule.scenario.moveToState(state)
            asked = 0
            compose.mainClock.advanceTimeBy(3000)
            return asked
        }
        assertEquals(0, askedIn(Lifecycle.State.CREATED))
        assertTrue(askedIn(Lifecycle.State.RESUMED) > 0)
    }

    private inner class FakePlayer : SimpleBasePlayer(Looper.getMainLooper()) {
        var timesLoaded = 0
        private var state = State.Builder().setAvailableCommands(Player.Commands.Builder().addAllCommands().build()).build()

        fun change(change: State.Builder.() -> Unit) =
            compose.runOnUiThread {
                handle(change)
                invalidateState()
            }

        private fun handle(change: State.Builder.() -> Unit): ListenableFuture<*> {
            state = state.buildUpon().apply(change).build()
            return Futures.immediateVoidFuture()
        }

        override fun getState() = state

        override fun handleSetMediaItems(items: List<MediaItem>, startIndex: Int, startPositionMs: Long) = handle {
            timesLoaded++
            setPlaylist(items.map { MediaItemData.Builder(it.mediaId).setMediaItem(it).setDurationUs(Util.msToUs(45 * MINUTE)).build() })
            setContentPositionMs(startPositionMs)
        }

        override fun handleRemoveMediaItems(fromIndex: Int, toIndex: Int) = handle {
            setPlaylist(emptyList())
            setPlaybackState(Player.STATE_ENDED)
        }

        override fun handlePrepare() = handle { setPlaybackState(Player.STATE_READY) }

        override fun handleSetPlayWhenReady(playWhenReady: Boolean) = handle {
            setPlayWhenReady(playWhenReady, Player.PLAY_WHEN_READY_CHANGE_REASON_USER_REQUEST)
        }
    }
}
