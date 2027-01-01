package one.jiri.easypodcast

import android.content.Intent
import android.net.Uri
import android.os.BatteryManager
import android.os.Looper
import androidx.work.Constraints
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.NetworkType
import androidx.work.PeriodicWorkRequestBuilder
import com.google.android.gms.wearable.MessageEvent
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf

fun message(path: String = "/refresh") = object : MessageEvent {
    override fun getPath() = path
    override fun getRequestId() = 1
    override fun getSourceNodeId() = "phone"
    override fun getData() = byteArrayOf()
}

@RunWith(RobolectricTestRunner::class)
class PhoneListenerTest {
    @get:Rule val server = FakeServer()
    private val listener by lazy { Robolectric.buildService(PhoneListener::class.java).get() }
    private val library get() = Store.library.value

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
        assertEquals(15 * MINUTE, wrist.periodicityInfo?.repeatIntervalMillis)
        assertNull(jobs("refresh").single().periodicityInfo)
    }

    private fun announceUpdate() {
        Store.context.sendBroadcast(Intent(Intent.ACTION_MY_PACKAGE_REPLACED).setPackage(Store.context.packageName))
        shadowOf(Looper.getMainLooper()).idle()
    }

    private fun updateFromTheHourlyVersion(wake: () -> Unit) {
        server.install()
        val hourly = PeriodicWorkRequestBuilder<DownloadWorker>(1, TimeUnit.HOURS)
            .setConstraints(Constraints(requiresCharging = true)).build()
        work.enqueueUniquePeriodicWork("downloads", ExistingPeriodicWorkPolicy.KEEP, hourly).result.get()
        repeat(2) { wake() }
        val charger = jobs("downloads").single()
        assertEquals(hourly.id, charger.id)
        assertEquals(15 * MINUTE, charger.periodicityInfo?.repeatIntervalMillis)
        assertEquals(15 * MINUTE, jobs("wrist").single().periodicityInfo?.repeatIntervalMillis)
    }

    @Test fun anUpdateShortensTheHourlyJobInPlaceAndAddsOneOnTheWrist() = updateFromTheHourlyVersion(::announceUpdate)

    @Test fun aMessageMakesUpForAnUpdateTheAppWasNotToldAbout() =
        updateFromTheHourlyVersion { listener.onMessageReceived(message()) }

    @Test fun anUpdateOfASignedOutWatchSchedulesNothing() {
        announceUpdate()
        assertTrue(jobs("downloads").isEmpty())
    }

    @Test fun aRefreshOnlyWakesASignedInWatchAndSynchronisesBeforeUnmeteredAccess() = runBlocking {
        listener.onMessageReceived(message())
        assertTrue(jobs("refresh").isEmpty())
        server.install()
        listener.onMessageReceived(message("/elsewhere"))
        assertTrue(jobs("refresh").isEmpty())
        repeat(3) { listener.onMessageReceived(message()) }
        val job = jobs("refresh").single()
        assertNull(job.periodicityInfo)
        assertEquals(Constraints(NetworkType.UNMETERED), job.constraints)
        assertEquals(0L, job.initialDelayMillis)
        withTimeout(2_000) { while ("GET /api/state" !in server.calls) delay(10) }
        assertFalse(jobs("refresh").single().state.isFinished)
    }

    @Test fun onTheChargerARefreshCanAskForWifiItself() {
        server.install()
        shadowOf(Store.context.getSystemService(BatteryManager::class.java)).setIsCharging(true)
        listener.onMessageReceived(message())
        val job = jobs("refreshOnCharger").single()
        assertNull(job.periodicityInfo)
        assertEquals(Constraints(requiresCharging = true), job.constraints)
    }

    @Test fun theManifestWakesTheListenerForTheRefreshMessage() {
        val intent = Intent("com.google.android.gms.wearable.MESSAGE_RECEIVED", Uri.parse("wear://phone/refresh"))
        val service = Store.context.packageManager.queryIntentServices(intent, 0).single().serviceInfo
        assertEquals(PhoneListener::class.java.name, service.name)
        assertTrue(service.exported)
    }

    @Test fun signingInAgainReportsToTheSameServerBeforePulling() = runBlocking {
        server.install(episode(1))
        server.answer = { snapshot(listOf(1)) }
        assertEquals("ok", request(server.session))
        assertTrue(Sync.sync())
        assertEquals(listOf("PUT /api/watch", "GET /api/state"), server.calls.take(2))
        assertEquals(listOf("""{"downloaded":[1]}"""), server.reports)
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
        server.reportStatus = 500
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
