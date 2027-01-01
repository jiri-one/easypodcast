package one.jiri.easypodcast

import android.content.Intent
import android.os.Looper
import androidx.work.Constraints
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.NetworkType
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf

@RunWith(RobolectricTestRunner::class)
class PhoneListenerTest {
    @get:Rule val server = FakeServer()
    private val listener by lazy { Robolectric.buildService(PhoneListener::class.java).get() }
    private val library get() = Store.library.value
    private val work get() = WorkManager.getInstance(Store.context)
    private fun jobs(name: String) = work.getWorkInfosForUniqueWork(name).get()

    private fun request(session: Session, path: String = "/session") =
        listener.onRequest("phone", path, json.encodeToString(session).encodeToByteArray()).result.decodeToString()

    @Test fun savesBeforeAcknowledgingAndSchedulesBothPeriodicJobsAndAPull() {
        assertEquals("ok", request(server.session))
        Store.open(Store.context)
        assertEquals(server.session, library.session)
        val charger = jobs("downloads").single()
        assertEquals(Constraints(requiresCharging = true), charger.constraints)
        assertEquals(15 * MINUTE, charger.periodicityInfo?.repeatIntervalMillis)
        val wrist = jobs("wrist").single()
        assertEquals(Constraints(NetworkType.UNMETERED, requiresBatteryNotLow = true), wrist.constraints)
        assertEquals(30 * MINUTE, wrist.periodicityInfo?.repeatIntervalMillis)
        assertNull(jobs("refresh").single().periodicityInfo)
    }

    @Test fun anUpdateShortensTheHourlyJobInPlaceAndAddsOneOnTheWrist() {
        server.install()
        val hourly = PeriodicWorkRequestBuilder<DownloadWorker>(1, TimeUnit.HOURS)
            .setConstraints(Constraints(requiresCharging = true)).build()
        work.enqueueUniquePeriodicWork("downloads", ExistingPeriodicWorkPolicy.KEEP, hourly).result.get()
        repeat(2) {
            Store.context.sendBroadcast(Intent(Intent.ACTION_MY_PACKAGE_REPLACED).setPackage(Store.context.packageName))
            shadowOf(Looper.getMainLooper()).idle()
        }
        val charger = jobs("downloads").single()
        assertEquals(hourly.id, charger.id)
        assertEquals(15 * MINUTE, charger.periodicityInfo?.repeatIntervalMillis)
        assertEquals(30 * MINUTE, jobs("wrist").single().periodicityInfo?.repeatIntervalMillis)
    }

    @Test fun signingInAgainReportsToTheSameServerBeforePulling() = runBlocking {
        server.install(episode(1))
        server.answer = {
            if (requestMethod == "PUT" && requestBody.reader().readText() == """{"downloaded":[1]}""") reply("", 204)
            else snapshot(listOf(1))
        }
        assertEquals("ok", request(server.session))
        assertTrue(Sync.sync())
        assertEquals(listOf("PUT /api/watch", "GET /api/state"), server.calls)
        assertEquals(setOf(1L), library.reported)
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
