package one.jiri.easypodcast

import androidx.work.NetworkType
import androidx.work.WorkManager
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.time.Duration.Companion.milliseconds
import kotlin.time.measureTime
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

@RunWith(RobolectricTestRunner::class)
class SyncTest {
    @get:Rule val server = FakeServer()
    private val library get() = Store.library.value
    private fun saved(id: Long) = library.episodes.single { it.id == id }

    @Test fun reportsEvenAnEmptyWatchBeforeTheFirstPullAndOnlyChangesAfterThat() = runBlocking {
        Store.update { Library(server.session) }
        val reports = mutableListOf<String>()
        server.answer = {
            if (requestMethod == "PUT") {
                reports += requestBody.reader().readText()
                reply("", 204)
            } else snapshot(emptyList())
        }
        assertTrue(Sync.sync())
        assertTrue(Sync.sync())
        assertEquals(listOf("PUT /api/watch", "GET /api/state", "GET /api/state"), server.calls)
        Store.update { it.copy(episodes = listOf(episode(2), episode(1, bytes = null))) }
        assertTrue(Sync.send())
        assertTrue(Sync.send())
        assertEquals(listOf("""{"downloaded":[]}""", """{"downloaded":[2]}"""), reports)
        assertEquals(setOf(2L), library.reported)
    }

    @Test fun aFailedReportStillPullsAndTriesAgainNextTime() = runBlocking {
        server.install(episode(1).copy(unsent = true))
        Store.update { it.copy(reported = emptySet()) }
        server.answer = {
            when (requestMethod) {
                "POST" -> reply(json.encodeToString(Receipt(listOf(episode(1).state), emptyList())))
                "PUT" -> reply("", if (server.calls.count { it == "PUT /api/watch" } == 1) 503 else 204)
                else -> snapshot(listOf(1), picked = listOf(1))
            }
        }
        assertTrue(Sync.sync())
        assertFalse(saved(1).unsent)
        assertEquals(emptySet<Long>(), library.reported)
        assertEquals(listOf(1L), library.picked)
        assertTrue(Sync.sync())
        assertEquals(setOf(1L), library.reported)
        assertEquals(listOf("POST /api/state", "PUT /api/watch", "GET /api/state", "PUT /api/watch", "GET /api/state"),
            server.calls)
    }

    @Test fun onlyANewPickTakesPrecedenceOverTheLastEpisodePlayedHere() = runBlocking {
        server.install(episode(1, positionMs = 10_000), episode(2), episode(3), picked = listOf(2, 3))
        Store.update { it.copy(lastPlayed = 1) }
        var picks = listOf(2L, 3L)
        server.answer = {
            when (requestURI.path) {
                "/api/state" -> snapshot(listOf(1, 2, 3), picked = picks)
                "/api/episodes/4" -> reply(server.details(4))
                else -> reply("""[{"id":9,"title":"Test"}]""")
            }
        }
        assertTrue(Sync.sync())
        assertEquals(1L, library.lastPlayed)
        picks = listOf(3)
        assertTrue(Sync.sync())
        assertEquals(1L, library.playable.first().id)
        picks = listOf(3, 4)
        assertTrue(Sync.sync())
        assertNull(library.lastPlayed)
        assertEquals(3L, library.playable.first().id)
        assertEquals(listOf(4L), library.missing)
        assertEquals("Test 4", saved(4).title)
    }

    @Test fun aServerWithoutWatchStillSuppliesTheQueue() = runBlocking {
        server.install(episode(1), episode(2), picked = listOf(2))
        Store.update { it.copy(lastPlayed = 1) }
        server.answer = { reply("""{"server_id":"server","episodes":[],"queue":{"episode_ids":[1]}}""") }
        assertTrue(Sync.sync())
        assertTrue(library.picked.isEmpty())
        assertEquals(listOf(1L), library.wanted)
        assertEquals(1L, library.lastPlayed)
    }

    @Test fun aPullReportsFilesItRemoved() = runBlocking {
        server.install(episode(1), episode(2))
        server.answer = {
            if (requestMethod == "PUT") reply("", 204)
            else snapshot(listOf(1, 2), episode(2, status = "played", minute = 2).state)
        }
        assertTrue(Sync.sync())
        assertEquals(listOf("GET /api/state", "PUT /api/watch"), server.calls)
        assertEquals(setOf(1L), library.reported)
    }

    @Test fun pullsOnlyTheMissingDetailsAndUsesTheValidator() = runBlocking {
        server.install(episode(1, minute = 2), episode(5, bytes = null))
        server.answer = {
            when {
                requestHeaders.getFirst("Authorization") != "Bearer watch" -> reply("", 401)
                requestHeaders.getFirst("If-None-Match") == "\"2\"" -> reply("", 304)
                requestURI.path == "/api/state" && server.calls.size > 1 -> reply("", 400)
                requestURI.path == "/api/state" -> snapshot(
                    listOf(4, 1, 2, 3),
                    episode(1, positionMs = 30_000, minute = 1).state,
                    episode(4, status = "played").state,
                    episode(8, positionMs = 15_000, minute = 3).state,
                )
                requestURI.path == "/api/podcasts" -> reply("""[{"id":9,"title":"News"}]""")
                else -> reply(server.details(requestURI.path.substringAfterLast('/').toLong()))
            }
        }
        assertTrue(Sync.sync())
        assertEquals(listOf(8L, 1L, 2L), library.wanted)
        assertEquals(listOf(1L, 2L, 3L), library.queue)
        assertEquals(setOf(1L, 8L, 2L), library.episodes.map { it.id }.toSet())
        assertEquals(0L, saved(1).state.positionMs)
        assertEquals(15_000L, saved(8).state.positionMs)
        assertEquals("News", saved(2).podcast)
        assertEquals(60_000L, saved(2).feedDurationMs)
        val first = library
        assertTrue(Sync.sync())
        assertEquals(first, library)
        assertEquals(listOf("GET /api/state", "GET /api/episodes/8", "GET /api/episodes/2",
            "GET /api/podcasts", "GET /api/state"), server.calls)
    }

    @Test fun failedDetailLeavesTheOldLibraryAndEtag() = runBlocking {
        server.install(episode(1))
        Store.update { it.copy(etag = "old") }
        val first = library
        server.answer = {
            when (requestURI.path) {
                "/api/state" -> snapshot(listOf(2, 3), episode(1, minute = 2, status = "played").state)
                "/api/episodes/2" -> reply(server.details(2))
                else -> reply("", 503)
            }
        }
        assertFalse(Sync.sync())
        assertEquals(first, library)
        assertEquals("GET /api/episodes/3", server.calls.last())
    }

    @Test fun aPositionRecordedDuringAPullYieldsOnlyToANewerOne() = runBlocking {
        server.install(episode(1), episode(2))
        server.answer = {
            when (requestURI.path) {
                "/api/state" -> snapshot(listOf(1, 2, 3),
                    episode(1, minute = 1, positionMs = 1_000).state,
                    episode(2, minute = 3, positionMs = 9_000).state)
                "/api/episodes/3" -> {
                    for (id in 1L..2L) Store.update {
                        it.change(id) { episode(id, minute = 2, positionMs = 5_000).copy(unsent = true) }
                    }
                    reply(server.details(3))
                }
                else -> reply("""[{"id":9,"title":"Test"}]""")
            }
        }
        assertTrue(Sync.sync())
        assertEquals(5_000L, saved(1).state.positionMs)
        assertTrue(saved(1).unsent)
        assertEquals(9_000L, saved(2).state.positionMs)
        assertFalse(saved(2).unsent)
    }

    @Test fun repairsFutureDropsUnknownAndConfirmsOnlyTheStateSent() = runBlocking {
        val batch = (1L..4L).map { episode(it, positionMs = 4_000, minute = 100).copy(unsent = true) }
        server.install(*batch.toTypedArray(), queue = listOf(2, 3, 4))
        val changed = episode(3, positionMs = 8_000, minute = 101).copy(unsent = true)
        val newer = episode(4, positionMs = 9_000, minute = 200).state
        val before = now()
        server.answer = {
            val request = json.parseToJsonElement(requestBody.reader().readText()).jsonObject
            if (request["server_id"].toString() != "\"server\"" || "queue" in request ||
                request["episodes"].toString() != json.encodeToString(batch.map { it.state })) {
                reply("", 400)
            } else {
                Store.update { it.change(3) { changed } }
                val stored = json.encodeToString(listOf(batch[2].state, newer))
                reply("""{"server_id":"server","episodes":$stored,"unknown":[2],"future":[1]}""")
            }
        }
        assertTrue(Sync.send())
        assertTrue(saved(1).unsent)
        assertTrue(saved(1).state.updatedAt in before..now())
        assertFalse(saved(2).unsent)
        assertEquals(changed, saved(3))
        assertEquals(newer, saved(4).state)
        assertFalse(saved(4).unsent)
    }

    @Test fun refusalKeepsTheLibraryAndCannotInvalidateANewerLogin() = runBlocking {
        server.install(episode(1).copy(unsent = true))
        val first = library
        server.answer = { reply("", 401) }
        assertFalse(Sync.send())
        assertEquals(first.copy(session = server.session.copy(token = null)), library)
        assertFalse(library.signedIn)
        Store.update { first }
        val next = server.session.copy(token = "replacement")
        server.answer = {
            Store.update { it.copy(session = next) }
            reply("", 401)
        }
        assertFalse(Sync.send())
        assertEquals(first.copy(session = next), library)
    }

    @Test fun changedIdentityDiscardsOldIdsAndStartsOver() = runBlocking {
        server.install(episode(1).copy(unsent = true))
        Store.update { it.copy(etag = "old") }
        server.answer = {
            when {
                requestMethod == "POST" -> reply("""{"server_id":"new"}""", 409)
                requestMethod == "PUT" -> reply("", 204)
                requestHeaders.containsKey("If-None-Match") -> reply("", 304)
                else -> snapshot(emptyList(), serverId = "new")
            }
        }
        val renamed = Library(server.session.copy(serverId = "new"))
        assertFalse(Sync.sync())
        assertEquals(renamed, library)
        assertTrue(Sync.sync())
        assertEquals(renamed.copy(etag = "\"2\"", reported = emptySet<Long>()), library)
        server.answer = { snapshot(emptyList(), serverId = "again") }
        assertFalse(Sync.sync())
        assertEquals(Library(server.session.copy(serverId = "again")), library)
    }

    @Test fun prePlayCheckDoesNotQueueBehindSyncAndHasATotalDeadline() = runBlocking {
        server.install(episode(1))
        val blocked = CountDownLatch(1)
        val release = CountDownLatch(1)
        server.answer = {
            if (requestURI.path == "/api/state") {
                blocked.countDown()
                release.await(5, TimeUnit.SECONDS)
                snapshot(listOf(1))
            } else {
                Thread.sleep(3_500)
                position(episode(1, minute = 2, positionMs = 8_000).state)
            }
        }
        val sync = async(Dispatchers.IO) { Sync.sync() }
        assertTrue(blocked.await(2, TimeUnit.SECONDS))
        val elapsed = measureTime { Sync.freshState(1) }
        release.countDown()
        assertTrue(elapsed.inWholeMilliseconds in 1_800..2_700)
        assertTrue(sync.await())
        assertEquals(0L, saved(1).state.positionMs)
        assertEquals(listOf("GET /api/state", "GET /api/episodes/1/state"), server.calls)
    }

    @Test fun reportsAdvanceAtLeastOneMillisecondAndNeverUndoTheEnd() {
        val old = episode(1, positionMs = 5_000, minute = 999_999)
        val moved = old.record(6_000, 20_000)
        assertEquals(old.state.updatedAt + 1.milliseconds, moved.state.updatedAt)
        val ended = moved.record(20_000, 20_000, ended = true)
        assertTrue(ended.unsent)
        assertEquals("played", ended.state.status)
        assertEquals(0L, ended.state.positionMs)
        assertEquals(ended, ended.record(10_000, null))
    }

    @Test fun anEpisodeThatMovesUpTheQueueIsFetchedFromAnUnchangedServer() = runBlocking {
        server.install(episode(1), episode(2), episode(3), queue = listOf(1, 2, 3, 4))
        Store.update { it.copy(etag = "\"2\"").change(1) { first -> first.copy(state = episode(1, status = "played").state) } }
        server.answer = {
            when {
                requestHeaders.getFirst("If-None-Match") == "\"2\"" -> reply("", 304)
                requestURI.path == "/api/state" -> snapshot(listOf(1, 2, 3, 4))
                requestURI.path == "/api/episodes/4" -> reply(server.details(4))
                else -> reply("""[{"id":9,"title":"Test"}]""")
            }
        }
        assertTrue(Sync.sync())
        assertEquals("Test 4", saved(4).title)
        assertEquals(listOf(4L), library.missing)
        assertEquals(listOf(2L, 3L, 4L), library.episodes.map { it.id })
    }

    @Test fun nothingMovesTheEpisodeThatPlays() = runBlocking {
        val remote = episode(1, minute = 5, positionMs = 45_000).state
        server.install(episode(1))
        server.answer = { if (requestURI.path == "/api/state") snapshot(listOf(1), remote) else position(remote) }
        Store.playing = 1
        assertTrue(Sync.sync())
        assertEquals(0L, saved(1).state.positionMs)
        Store.playing = null
        Sync.freshState(1)
        assertEquals(45_000L, saved(1).state.positionMs)
    }

    @Test fun failedSendsLeaveOneNetworkJobAndKeepTheOriginalChange() = runBlocking {
        val local = episode(1, positionMs = 10_000).copy(unsent = true)
        server.install(local)
        server.answer = { reply("", 503) }
        assertFalse(Sync.send())
        assertFalse(Sync.send())
        val work = WorkManager.getInstance(Store.context).getWorkInfosForUniqueWork("send").get().single()
        assertEquals(NetworkType.CONNECTED, work.constraints.requiredNetworkType)
        assertNull(work.periodicityInfo)
        assertEquals(local, saved(1))
    }
}
