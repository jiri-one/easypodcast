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
    fun picksIncludeTheSameThreeTheWatchWouldKeepAnyway() {
        val library = signedIn.copy(
            queue = listOf(2, 3, 4, 5),
            picked = listOf(6, 3, 7, 1, 8),
            episodes = listOf(episode(1, positionMs = 10_000), episode(2), episode(6)),
        )
        assertEquals(listOf(6L, 3L, 7L, 1L, 8L, 2L), library.wanted)
        assertEquals(listOf(3L, 7L, 8L), library.missing)
        assertEquals(listOf(1L, 6L, 2L), library.playableIds())
    }

    @Test
    fun finishedPicksLeaveBothListsEvenBeforeTheServerKnows() {
        val library = signedIn.copy(
            queue = listOf(1, 2, 3),
            picked = listOf(1, 2, 4),
            episodes = listOf(episode(1, status = "played"), episode(2, status = "dismissed"), episode(4)),
        )
        assertEquals(listOf(4L, 3L), library.wanted)
        assertEquals(listOf(4L), library.playableIds())
        assertEquals(listOf(4L), library.cleaned().picked)
    }

    @Test
    fun theLastStartedHereThenPicksThenThreeOthersAtMost() {
        val library = signedIn.copy(
            queue = listOf(9, 8, 7, 6, 5, 4, 3),
            picked = listOf(4, 1, 3, 2),
            lastPlayed = 5,
            episodes = (1L..9L).map {
                if (it in listOf(1L, 2L, 5L, 6L)) episode(it, positionMs = 10_000, minute = it.toInt())
                else episode(it)
            },
        )
        assertEquals(listOf(5L, 2L, 1L, 4L, 3L, 6L, 9L), library.listed.map { it.id })
        assertEquals(listOf(2L, 1L, 4L, 3L, 6L, 5L, 9L, 8L, 7L), library.copy(lastPlayed = 9).playableIds())
        assertEquals(listOf(1L, 2L, 4L, 3L, 6L, 5L, 9L), library.copy(lastPlayed = 1).listed.map { it.id })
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
    fun aLibraryFromBeforePicksStillOpens() {
        val old = """{"queue":[2],"etag":"old","waiting":"WIFI"}"""
        Store.context.getSharedPreferences("library", 0).edit().putString("library", old).apply()
        Store.open(Store.context)
        assertEquals(Library(queue = listOf(2), etag = "old", waiting = Waiting.WIFI), Store.library.value)
    }

    @Test
    fun everythingSurvivesARestart() {
        val library =
            signedIn.copy(
                queue = listOf(1, 2),
                episodes = listOf(episode(1, positionMs = 20_000, minutes = null).copy(unsent = true)),
                waiting = Waiting.SPACE,
                picked = listOf(2),
                reported = setOf(1),
                lastPlayed = 1,
            )
        Store.update { library }
        Store.open(RuntimeEnvironment.getApplication())
        assertEquals(library, Store.library.value)
    }
}
