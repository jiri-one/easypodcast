package one.jiri.easypodcast

import android.content.Intent
import androidx.work.WorkManager
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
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

    @Test fun savesBeforeAcknowledgingAndSchedulesChargingWork() {
        assertEquals("ok", request(server.session))
        Store.open(Store.context)
        assertEquals(server.session, library.session)
        val work = WorkManager.getInstance(Store.context)
        for (i in 1..100) {
            val job = work.getWorkInfosForUniqueWork("downloads").get().singleOrNull()
            if (job != null) {
                assertTrue(job.constraints.requiresCharging())
                assertEquals(3_600_000L, job.periodicityInfo?.repeatIntervalMillis)
                return
            }
            Thread.sleep(10)
        }
        fail("No download scheduled")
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
        assertEquals(before.copy(session = fresh), library)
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
        for (invalid in listOf(
            next.copy(token = null), next.copy(token = ""), next.copy(token = "a\nb"), next.copy(serverId = " "),
            next.copy(serverUrl = "file:///test"), next.copy(serverUrl = "https://u@host/path"),
            next.copy(serverUrl = "http://host/"), next.copy(serverUrl = "https://host?bad"),
        )) {
            assertNotEquals("ok", request(invalid))
            assertEquals(before, library)
        }
    }

    @Test fun debugSignInConsumesThePrivateFile() {
        val file = File(Store.context.filesDir, "session.json")
        file.writeText(json.encodeToString(server.session))
        DebugSignIn().onReceive(Store.context, Intent())
        assertEquals(server.session, library.session)
        assertFalse(file.exists())
    }
}
