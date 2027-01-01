package one.jiri.easypodcast

import androidx.work.WorkManager
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner

@RunWith(RobolectricTestRunner::class)
class PhoneListenerTest {
    @get:Rule val server = FakeServer()
    private val listener by lazy { Robolectric.buildService(PhoneListener::class.java).get() }
    private val library get() = Store.library.value

    private fun request(session: Session, path: String = "/session") =
        listener.onRequest("phone", path, json.encodeToString(session).encodeToByteArray()).result.decodeToString()

    @Test fun savesBeforeAcknowledgingAndSchedulesChargingWork() = runBlocking {
        assertEquals("ok", request(server.session))
        Store.open(Store.context)
        assertEquals(server.session, library.session)
        val work = WorkManager.getInstance(Store.context).getWorkInfosForUniqueWorkFlow("downloads")
        val job = withTimeout(2_000) { work.first { it.isNotEmpty() } }.single()
        assertTrue(job.constraints.requiresCharging())
        assertEquals(3_600_000L, job.periodicityInfo?.repeatIntervalMillis)
    }

    @Test fun replacingATokenKeepsTheLibraryAndRevokesOnlyTheOldToken() {
        server.install(episode(1).copy(unsent = true))
        val before = library
        val revoked = CountDownLatch(1)
        server.answer = {
            if (requestMethod == "POST" && requestURI.path == "/api/logout" &&
                requestHeaders.getFirst("Authorization") == "Bearer watch") revoked.countDown()
            reply("", 204)
        }
        val fresh = server.session.copy(token = "new")
        assertEquals("ok", request(fresh))
        assertTrue(revoked.await(2, TimeUnit.SECONDS))
        assertEquals(before.copy(session = fresh, reported = null), library)
    }

    @Test fun anotherServerCannotInheritFilesQueueOrUnsentChanges() {
        server.install(episode(1).copy(unsent = true))
        Store.update { it.copy(etag = "old") }
        Store.directory.mkdirs()
        Store.file(1).writeText("old server")
        val fresh = server.session.copy(token = "new", serverId = "other")
        assertEquals("ok", request(fresh))
        assertEquals(Library(session = fresh), library)
        assertFalse(Store.file(1).exists())
    }

    @Test fun refusesGarbageWithoutChangingTheSession() {
        server.install(episode(1))
        val before = library
        val next = server.session.copy(token = "new")
        assertNotEquals("ok", request(next, "/elsewhere"))
        assertNotEquals("ok", listener.onRequest("phone", "/session", byteArrayOf(123)).result.decodeToString())
        assertNotEquals("ok", request(next.copy(token = null)))
        assertEquals(before, library)
    }
}
