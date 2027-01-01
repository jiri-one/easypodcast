package one.jiri.easypodcast

import android.view.ViewGroup
import android.widget.TextView
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.getOrNull
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.view.descendants
import androidx.wear.compose.material3.AppScaffold
import androidx.wear.compose.material3.TimeSource
import androidx.wear.compose.material3.TimeText
import com.github.takahirom.roborazzi.RoborazziOptions
import com.github.takahirom.roborazzi.captureRoboImage
import kotlin.math.hypot
import one.jiri.easypodcast.ui.AmbientScreen
import one.jiri.easypodcast.ui.ListScreen
import one.jiri.easypodcast.ui.PlayerScreen
import one.jiri.easypodcast.ui.WatchTheme
import one.jiri.easypodcast.ui.note
import one.jiri.easypodcast.ui.remaining
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.ExternalResource
import org.junit.runner.RunWith
import org.robolectric.ParameterizedRobolectricTestRunner
import org.robolectric.ParameterizedRobolectricTestRunner.Parameters
import org.robolectric.RuntimeEnvironment

private const val LONG_TITLE = "Jak se staví dřevěný most přes rozvodněnou horskou řeku, druhá část"
private const val LONG_PODCAST = "Vymyšlené rozhovory o řemeslech a krajině"

private val inProgress = episode(1, "Epizoda 12", positionMs = 11 * MINUTE, minute = 1)
private val queued = episode(2, LONG_TITLE, LONG_PODCAST, minutes = 72, bytes = 86_400_000)
private val short = episode(3, "Krátce o počasí", "Ranní ukázka", minutes = 9, bytes = 8_700_000)
private val names = listOf(inProgress, queued, short).flatMap { listOf(it.title, it.podcast) }
private val full = signedIn.copy(queue = listOf(2, 3), episodes = listOf(inProgress, queued, short))

@RunWith(ParameterizedRobolectricTestRunner::class)
class ScreensTest(private val language: String, private val size: Int, private val fontScale: Float) {
    @get:Rule(order = 0)
    val device =
        object : ExternalResource() {
            override fun before() {
                RuntimeEnvironment.setQualifiers("$language-w${size}dp-h${size}dp-round-watch-xhdpi")
                RuntimeEnvironment.setFontScale(fontScale)
            }
        }

    @get:Rule(order = 1)
    val compose = createComposeRule()

    @Test
    fun list() = check("list", list = true) { ListScreen(full.playable, note = null) {} }

    @Test
    fun listWhileDownloading() =
        check("list_downloading", list = true) { ListScreen(listOf(inProgress), note(full, downloading = 42)) {} }

    @Test fun signIn() = checkEmpty("sign_in", Library())

    @Test fun emptyQueue() = checkEmpty("queue_empty", signedIn)

    @Test fun waitingForTheCharger() = checkWaiting(Waiting.CHARGER)

    @Test fun waitingForWifi() = checkWaiting(Waiting.WIFI)

    @Test fun waitingForSpace() = checkWaiting(Waiting.SPACE)

    @Test fun waitingForAnotherAttempt() = checkWaiting(Waiting.RETRY)

    @Test fun player() = checkPlayer("player", inProgress)

    @Test fun playerWithALongTitle() = checkPlayer("player_long", queued, playing = false)

    @Test fun playerWithoutHeadphones() = checkPlayer("player_headphones", inProgress, false, R.string.connect_headphones)

    @Test fun playerAfterAnError() = checkPlayer("player_error", inProgress, false, R.string.playback_failed)

    @Test
    fun ambient() =
        check("ambient", ambient = true) {
            AmbientScreen("Epizoda 12", stringResource(R.string.until, if (language == "en") "10:43 PM" else "10:43"))
        }

    @Test
    fun ambientPaused() =
        check("ambient_paused", ambient = true) {
            AmbientScreen(LONG_TITLE, LocalContext.current.remaining(0, 72 * MINUTE))
        }

    @Test fun tile() = checkTile("tile", full)

    @Test fun tileWithALongTitle() = checkTile("tile_long", full.copy(episodes = listOf(queued)))

    @Test fun tileWithoutEpisodes() = checkTile("tile_empty", signedIn.copy(queue = listOf(1)))

    @Test fun tileBeforeSigningIn() = checkTile("tile_sign_in", Library())

    @Composable private fun note(library: Library, downloading: Int? = null) = LocalContext.current.note(library, downloading)

    private fun checkWaiting(reason: Waiting) =
        checkEmpty("waiting_${reason.name.lowercase()}", signedIn.copy(queue = listOf(1), waiting = reason))

    private fun checkEmpty(name: String, library: Library) =
        check(name) { ListScreen(emptyList(), note(library)) {} }

    private fun checkPlayer(name: String, episode: Episode, playing: Boolean = true, problem: Int? = null) =
        check(name) {
            val position = episode.state.positionMs
            PlayerScreen(
                episode.title,
                episode.podcast,
                problem?.let { stringResource(it) } ?: LocalContext.current.remaining(position, episode.durationMs),
                position.toFloat() / episode.durationMs!!,
                playing,
                onPlayPause = {},
                onBack = {},
                onForward = {},
                onVolume = {},
            )
        }

    private fun checkTile(name: String, library: Library) {
        lateinit var tile: ViewGroup
        compose.setContent {
            AndroidView(
                { context -> tileView(context, library, size, fontScale).also { tile = it } },
                Modifier.fillMaxSize().background(Color.Black),
            )
        }
        compose.waitForIdle()
        val ownTexts = tile.descendants.filterIsInstance<TextView>().filter { it.text.toString() !in names }.toList()
        assertTrue(ownTexts.isNotEmpty())
        for (view in ownTexts) {
            val cut = (0 until view.lineCount).any { view.layout.getEllipsisCount(it) > 0 } || view.layout.height > view.height
            assertFalse("“${view.text}” in $language, $size dp, font $fontScale does not fit", cut)
        }
        if (language == "cs") snapshot(name)
    }

    private fun check(name: String, ambient: Boolean = false, list: Boolean = false, screen: @Composable () -> Unit) {
        compose.setContent {
            WatchTheme(ambient) {
                AppScaffold(timeText = { TimeText(timeSource = FixedTime) }) { screen() }
            }
        }
        assertNothingIsCut(list)
        if (language == "cs") snapshot(name)
    }

    private fun snapshot(name: String) {
        val font = if (fontScale > 1) "_large" else ""
        compose.onRoot().captureRoboImage(
            "src/test/screenshots/${name}_$size$font.png",
            RoborazziOptions(recordOptions = RoborazziOptions.RecordOptions(applyDeviceCrop = true)),
        )
    }

    private fun assertNothingIsCut(list: Boolean) {
        val radius = compose.onRoot().fetchSemanticsNode().size.width / 2f
        val texts =
            compose.onAllNodes(SemanticsMatcher.keyIsDefined(SemanticsActions.GetTextLayoutResult), useUnmergedTree = true)
                .fetchSemanticsNodes()
        assertTrue(texts.isNotEmpty())
        for (node in texts) {
            val layout = mutableListOf<TextLayoutResult>()
            node.config.getOrNull(SemanticsActions.GetTextLayoutResult)?.action?.invoke(layout)
            val text = layout.single()
            val label = "“${text.layoutInput.text}” in $language, $size dp, font $fontScale"
            // Names from the feeds have any length.
            if (text.layoutInput.text.text !in names) {
                assertFalse("$label does not fit", text.hasVisualOverflow)
            }
            if (list) continue

            val position = node.positionInRoot
            for (line in 0 until text.lineCount) {
                val bottom = position.y + text.getLineBaseline(line)
                val top = bottom - 0.7f * (text.getLineBottom(line) - text.getLineTop(line))
                for (x in listOf(text.getLineLeft(line), text.getLineRight(line))) {
                    for (y in listOf(top, bottom)) {
                        val distance = hypot(position.x + x - radius, y - radius)
                        assertTrue("$label leaves the round screen", distance <= radius)
                    }
                }
            }
        }
    }

    companion object {
        @JvmStatic
        @Parameters(name = "{0} {1} dp font {2}")
        fun devices() =
            listOf("en", "cs").flatMap { language ->
                listOf(192, 227).flatMap { size -> listOf(1f, 1.24f).map { arrayOf<Any>(language, size, it) } }
            }
    }
}

private object FixedTime : TimeSource {
    @Composable override fun currentTime() = "10:09"
}
