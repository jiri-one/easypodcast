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

    @Test fun positionsRecordedDuringAPullSurviveBothOlderAndNewerRemoteStates() = runBlocking {
        server.install(episode(1), episode(2))
        val pending = episode(1, minute = 2, positionMs = 5_000).copy(unsent = true)
        server.answer = {
            when (requestURI.path) {
                "/api/state" -> snapshot(listOf(1, 2, 3),
                    episode(1, minute = 1, positionMs = 1_000).state,
                    episode(2, minute = 3, positionMs = 9_000).state)
                "/api/episodes/3" -> {
                    Store.update { it.change(1) { pending }.change(2) { pending.copy(id = 2, state = pending.state.copy(episodeId = 2)) } }
                    reply(server.details(3))
                }
                else -> reply("""[{"id":9,"title":"Test"}]""")
            }
        }
        assertTrue(Sync.sync())
        assertEquals(5_000L, saved(1).state.positionMs)
        assertEquals(9_000L, saved(2).state.positionMs)
        assertEquals(5_000L, saved(1).pending?.positionMs)
        assertEquals(5_000L, saved(2).pending?.positionMs)
    }

    @Test fun repairsFutureDropsUnknownAndConfirmsOnlyTheStateSent() = runBlocking {
        val batch = (1L..4L).map { episode(it, positionMs = 4_000, minute = 100).copy(unsent = true) }
        server.install(*batch.toTypedArray(), queue = listOf(2, 3, 4))
        val changed = episode(3, positionMs = 8_000, minute = 101).copy(unsent = true)
        val before = now()
        server.answer = {
            val request = json.parseToJsonElement(requestBody.reader().readText()).jsonObject
            if (request["server_id"].toString() != "\"server\"" || "queue" in request ||
                request["episodes"].toString() != json.encodeToString(batch.map { it.state })) {
                reply("", 400)
            } else {
                Store.update { it.change(3) { changed } }
                reply(json.encodeToString(Receipt("server", batch.takeLast(2).map { it.state }, listOf(2), listOf(1))))
            }
        }
        assertTrue(Sync.send())
        assertTrue(saved(1).unsent)
        assertTrue(saved(1).state.updatedAt in before..now())
        assertFalse(saved(2).unsent)
        assertEquals(changed, saved(3))
        assertFalse(saved(4).unsent)
    }

    @Test fun refusalKeepsTheLibraryAndCannotInvalidateANewerLogin() = runBlocking {
        server.install(episode(1).copy(unsent = true))
        val first = library
        server.answer = { reply("", 401) }
        assertFalse(Sync.send())
        assertEquals(first.copy(session = server.session.copy(token = null)), library)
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
                requestHeaders.containsKey("If-None-Match") -> reply("", 304)
                else -> snapshot(emptyList(), serverId = "new")
            }
        }
        assertTrue(Sync.sync())
        assertEquals(Library(session = server.session.copy(serverId = "new"), etag = "\"2\""), library)
        server.answer = { snapshot(emptyList(), serverId = "again") }
        assertTrue(Sync.sync())
        assertEquals("again", library.session?.serverId)
        assertEquals(4, server.calls.size)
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
        assertEquals(moved, moved.record(6_000, 20_000))
        val ended = moved.record(20_000, 20_000, ended = true)
        assertTrue(ended.unsent)
        assertEquals("played", ended.state.status)
        assertEquals(0L, ended.state.positionMs)
        assertEquals(ended, ended.record(10_000, null))
    }

    @Test fun finishingDuringAPullMakesRoomForAnotherQueueEntry() = runBlocking {
        server.install(episode(1))
        server.answer = {
            when (requestURI.path) {
                "/api/state" -> snapshot(listOf(1, 2, 3, 4))
                "/api/episodes/2" -> {
                    Store.update { it.change(1) { first -> first.record(0, 60_000, ended = true) } }
                    reply(server.details(2))
                }
                "/api/podcasts" -> reply("""[{"id":9,"title":"Test"}]""")
                else -> reply(server.details(requestURI.path.substringAfterLast('/').toLong()))
            }
        }
        assertTrue(Sync.sync())
        assertEquals(listOf(2L, 3L, 4L), library.missing)
        assertEquals("Test 4", saved(4).title)
        assertTrue(saved(1).unsent)
        assertNull(saved(1).bytes)
        assertEquals(1, server.calls.count { it == "GET /api/podcasts" })
    }

    @Test fun aPositionIgnoredDuringPlaybackIsFetchedAgainAfterPausing() = runBlocking {
        server.install(episode(1))
        server.answer = {
            if (requestHeaders.getFirst("If-None-Match") == "\"2\"") reply("", 304)
            else snapshot(listOf(1), episode(1, minute = 5, positionMs = 45_000).state)
        }
        Store.playing = 1
        assertTrue(Sync.sync())
        assertEquals(0L, saved(1).state.positionMs)
        Store.playing = null
        assertTrue(Sync.sync())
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

    @Test fun anOlderQueueCannotReorderEpisodesWhenAStatusChanges() = runBlocking {
        server.install(episode(1), episode(2))
        server.answer = { snapshot(listOf(2, 1), episode(1, status = "played", minute = 2).state) }
        assertTrue(Sync.sync())
        assertEquals(listOf(2L), library.queue)
        server.answer = {
            when (requestURI.path) {
                "/api/state" -> reply(json.encodeToString(Snapshot(
                    "server", listOf(episode(1, minute = 3).state), Queue(listOf(1, 2), at(0)),
                )))
                "/api/episodes/1" -> reply(server.details(1))
                else -> reply("""[{"id":9,"title":"Test"}]""")
            }
        }
        assertTrue(Sync.sync())
        assertEquals(listOf(2L, 1L), library.queue)
    }
}
