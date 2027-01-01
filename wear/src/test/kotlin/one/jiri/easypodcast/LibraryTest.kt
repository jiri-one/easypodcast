package one.jiri.easypodcast

import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment

@RunWith(RobolectricTestRunner::class)
class LibraryTest {
    private fun Library.playableIds() = playable.map { it.id }

    @Test
    fun theNewestInProgressAndThenTheQueueAreWanted() {
        val library =
            signedIn.copy(
                queue = listOf(1, 2, 3, 4),
                episodes =
                    listOf(
                        episode(1),
                        episode(2, positionMs = 20_000, minute = 1),
                        episode(8, positionMs = 20_000, minute = 2),
                        episode(9, positionMs = 9_999, minute = 3),
                    ),
            )
        assertEquals(listOf(8L, 1L, 2L), library.wanted)
        assertEquals(emptyList<Long>(), library.missing)
        assertEquals(listOf(1L, 2L, 3L), library.copy(episodes = emptyList()).missing)
    }

    @Test
    fun aFinishedEpisodeMakesRoomForTheNextOne() {
        val episodes = listOf(episode(1, status = "played", minute = 5), episode(2), episode(3, status = "dismissed"))
        val library = signedIn.copy(queue = listOf(1, 2, 3, 4), episodes = episodes)
        assertEquals(listOf(2L, 4L), library.wanted)
        assertEquals(listOf(4L), library.missing)
        assertEquals(listOf(2L), library.playableIds())
    }

    @Test
    fun aFinishedEpisodeLeavesOnlyAfterItIsSent() {
        val finished = episode(1, status = "played").copy(unsent = true)
        val library = signedIn.copy(queue = listOf(1, 2), episodes = listOf(finished, episode(2))).cleaned()
        assertEquals(listOf(finished.copy(bytes = null), episode(2)), library.episodes)
        val sent = library.change(1) { it.copy(unsent = false) }.cleaned()
        assertEquals(listOf(episode(2)), sent.episodes)
        assertEquals(listOf(2L), sent.wanted)
    }

    @Test
    fun theListStartsWithTheNewestInProgressAndEndsWithWhatIsNoLongerQueued() {
        val library =
            signedIn.copy(
                queue = listOf(4, 3, 5),
                episodes =
                    listOf(
                        episode(9),
                        episode(1, positionMs = 20_000, minute = 1),
                        episode(2, positionMs = 20_000, minute = 2),
                        episode(3),
                        episode(4),
                        episode(5, bytes = null),
                    ),
            )
        assertEquals(listOf(2L, 1L, 4L, 3L, 9L), library.playableIds())
    }

    @Test
    fun everythingSurvivesARestart() {
        val library =
            signedIn.copy(
                queue = listOf(1, 2),
                episodes = listOf(episode(1, positionMs = 20_000, minutes = null).copy(unsent = true)),
                waiting = Waiting.SPACE,
            )
        Store.update { library }
        Store.open(RuntimeEnvironment.getApplication())
        assertEquals(library, Store.library.value)
    }
}
