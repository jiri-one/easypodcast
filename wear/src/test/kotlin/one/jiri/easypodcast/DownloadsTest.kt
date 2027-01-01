package one.jiri.easypodcast

import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkRequest
import android.os.BatteryManager
import androidx.work.Data
import androidx.work.DelegatingWorkerFactory
import androidx.work.ListenableWorker.Result
import androidx.work.NetworkType
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import androidx.work.impl.utils.taskexecutor.WorkManagerTaskExecutor
import com.google.common.util.concurrent.Futures
import com.sun.net.httpserver.HttpExchange
import java.io.File
import java.net.URL
import java.util.UUID
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executor
import java.util.concurrent.TimeUnit
import kotlin.coroutines.EmptyCoroutineContext
import kotlin.time.measureTime
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import one.jiri.easypodcast.ui.note
import org.junit.Assert.*
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.Implementation
import org.robolectric.annotation.Implements
import org.robolectric.shadows.ShadowConnectivityManager
import org.robolectric.shadows.ShadowNetwork
import org.robolectric.shadows.ShadowStatFs

@Implements(Network::class)
class Wifi : ShadowNetwork() {
    companion object {
        val paths = CopyOnWriteArrayList<String>()
    }

    @Implementation
    fun openConnection(url: URL) = url.openConnection().also { paths += url.path }
}

@Implements(ConnectivityManager::class)
class Connectivity : ShadowConnectivityManager() {
    val timeouts = mutableListOf<Int>()
    var available = true

    @Implementation
    override fun requestNetwork(request: NetworkRequest, callback: ConnectivityManager.NetworkCallback, timeout: Int) {
        super.requestNetwork(request, callback, timeout)
        timeouts += timeout
        if (available) callback.onAvailable(ShadowNetwork.newInstance(42))
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(shadows = [Wifi::class, Connectivity::class])
class DownloadsTest {
    @get:Rule val server = FakeServer()
    @get:Rule val publisher = FakeServer()
    private val api get() = Api(server.session)
    private val file get() = Store.file(1)
    private val part get() = File(Store.directory, "1.part")
    private val saved get() = Store.library.value.episodes.first()
    private val battery get() = shadowOf(Store.context.getSystemService(BatteryManager::class.java))
    private val connectivity get() = shadowOf(Store.context.getSystemService(ConnectivityManager::class.java)) as Connectivity
    private val library get() = Store.library.value
    private val reports = CopyOnWriteArrayList<String>()
    @Volatile private var picks = emptyList<Long>()

    @Before fun init() {
        server.install(episode(1, bytes = null))
        Wifi.paths.clear()
        Store.directory.mkdirs()
        space(512)
    }

    private fun space(mb: Int) {
        val blocks = mb * 1024 * 1024 / ShadowStatFs.BLOCK_SIZE
        ShadowStatFs.registerStats(Store.directory, blocks, blocks, blocks)
    }

    private fun audio(serve: HttpExchange.() -> Unit) {
        server.answer = {
            if (requestURI.path == "/api/episodes/1") reply(server.details(1))
            else if (requestURI.path == "/audio/1" && requestHeaders.getFirst("Accept-Encoding") == "identity") serve()
            else reply("", 404)
        }
    }

    private fun serve(queue: List<Long>, audio: HttpExchange.(Long) -> Unit = { reply("test") }) {
        server.answer = {
            val path = requestURI.path
            when {
                path == "/api/state" -> snapshot(queue, picked = picks)
                path == "/api/podcasts" -> reply("""[{"id":9,"title":"Test"}]""")
                path == "/api/watch" && requestMethod == "PUT" -> {
                    reports += requestBody.reader().readText()
                    reply("", 204)
                }
                path.startsWith("/api/episodes/") -> reply(server.details(path.substringAfterLast('/').toLong()))
                path.startsWith("/audio/") -> audio(path.substringAfterLast('/').toLong())
                else -> reply("", 404)
            }
        }
    }

    private fun HttpExchange.half() {
        sendResponseHeaders(200, 8)
        responseBody.write("abcd".toByteArray())
        responseBody.flush()
    }

    private fun halfUntil(released: CountDownLatch) = audio {
        half()
        released.await(4, TimeUnit.SECONDS)
        responseBody.write("efgh".toByteArray())
    }

    private suspend fun untilHalf() = withTimeout(2_000) { Downloads.progress.first { it == 50 } }

    private suspend fun interrupt(validator: String = "\"v1\"") {
        audio {
            responseHeaders.set("ETag", validator)
            half()
        }
        assertTrue(runCatching { Downloads.download(api, 1) }.isFailure)
        Store.update { it.copy(waiting = Waiting.RETRY) }
        assertFalse(file.exists())
        assertNull(saved.bytes)
        assertEquals("abcd", part.readText())
        assertNull(Downloads.progress.value)
    }

    @Test fun continuesAPartialFileWithItsStrongValidator() = runBlocking {
        interrupt()
        audio {
            if (requestHeaders.getFirst("Range") == "bytes=4-" && requestHeaders.getFirst("If-Range") == "\"v1\"") {
                responseHeaders.set("Content-Range", "bytes 4-7/8")
                responseHeaders.set("ETag", "\"v1\"")
                reply("efgh", 206)
            } else reply("", 400)
        }
        Downloads.download(api, 1)
        assertEquals("abcdefgh", file.readText())
        assertFalse(part.exists())
        assertEquals(8L, saved.bytes)
        assertEquals(2, server.calls.count { it == "GET /api/episodes/1" })
        assertNull(Downloads.progress.value)
    }

    @Test fun aChangedValidatorAndFullResponseReplaceThePartialFile() = runBlocking {
        interrupt()
        audio {
            if (requestHeaders.getFirst("If-Range") != "\"v1\"") reply("", 400)
            else {
                responseHeaders.set("ETag", "\"v2\"")
                reply("new")
            }
        }
        Downloads.download(api, 1)
        assertEquals("new", file.readText())
    }

    @Test fun aWeakValidatorCannotResume() = runBlocking {
        interrupt("W/\"weak\"")
        audio {
            if ("Range" in requestHeaders) reply("", 400) else reply("replacement")
        }
        Downloads.download(api, 1)
        assertEquals("replacement", file.readText())
    }

    @Test fun followsARedirectWithoutSendingTheServerToken() = runBlocking {
        audio {
            responseHeaders.set("Location", publisher.url.replace("127.0.0.1", "localhost") + "/show")
            reply("", 302)
        }
        publisher.answer = {
            if ("Authorization" in requestHeaders) reply("", 403) else reply("news")
        }
        Downloads.download(api, 1)
        assertEquals("news", file.readText())
        assertEquals(listOf("GET /show"), publisher.calls)
    }

    @Test fun rejectsHtmlJsonAndEmptyFiles() = runBlocking {
        for (type in listOf("Text/HTML", "application/json; charset=utf-8", "audio/mpeg")) {
            audio {
                responseHeaders.set("Content-Type", type)
                reply(if (type == "audio/mpeg") "" else "error")
            }
            assertTrue(runCatching { Downloads.download(api, 1) }.isFailure)
            assertFalse(file.exists())
            assertNull(saved.bytes)
        }
    }

    @Test fun protectsTheReserveAndEvictsOnlyUnwantedUnloadedFiles() = runBlocking {
        server.install(episode(1, bytes = null), episode(2), episode(3), episode(4), queue = listOf(1, 2))
        for (id in 2L..4L) Store.file(id).writeText("data")
        Store.loaded = 3
        space(256)
        audio { reply("abc") }
        val error = runCatching { Downloads.download(api, 1) }.exceptionOrNull()
        assertTrue(error is Downloads.NoSpace)
        assertFalse(file.exists())
        assertTrue(Store.file(2).exists())
        assertTrue(Store.file(3).exists())
        assertFalse(Store.file(4).exists())
        assertEquals(listOf(1L), Store.library.value.missing)
    }

    @Test fun finishedAndStaleFilesGoFirstAndUnwantedFilesWaitForReplacements() {
        server.install(episode(1, bytes = null), episode(2, status = "played"), episode(3), episode(4),
            queue = listOf(1))
        for (id in 2L..5L) Store.file(id).writeText("data")
        val stale = File(Store.directory, "3.part").apply { writeText("old") }
        Store.loaded = 4
        Store.update { it.cleaned() }
        assertFalse(Store.file(2).exists())
        assertFalse(Store.file(5).exists())
        assertFalse(stale.exists())
        assertTrue(Store.file(3).exists())
        file.writeText("audio")
        Store.update { it.change(1) { episode -> episode.copy(bytes = 5) } }
        Store.update { it.cleaned() }
        assertTrue(file.exists())
        assertFalse(Store.file(3).exists())
        assertTrue(Store.file(4).exists())
        Store.loaded = null
        Store.update { it.cleaned() }
        assertFalse(Store.file(4).exists())
        assertEquals(listOf(1L), Store.library.value.playable.map { it.id })
    }

    @Test fun cancellationReturnsBeforeTheNextByteAndNeverInstallsTheFile() = runBlocking {
        val release = CountDownLatch(1)
        halfUntil(release)
        val download = launch(Dispatchers.IO) { Downloads.download(api, 1) }
        untilHalf()
        val time = measureTime { download.cancelAndJoin() }
        release.countDown()
        assertTrue(time.inWholeMilliseconds < 1_000)
        assertNull(Downloads.progress.value)
        assertFalse(file.exists())
        assertNull(saved.bytes)
    }

    @Test fun aCompleteLibraryNeedsNoWifi() = runBlocking {
        server.install(episode(1))
        file.writeText("ok")
        server.answer = { snapshot(listOf(1)) }
        assertEquals(Waiting.CHARGER, Downloads.run())
        assertEquals(listOf("GET /api/state"), server.calls)
    }

    @Test fun releasesTheNetworkRequestWhenWifiIsUnavailable() = runBlocking {
        battery.setIsCharging(true)
        server.answer = { snapshot(listOf(1)) }
        connectivity.available = false
        val before = connectivity.networkCallbacks.toSet()
        val job = async { Downloads.run() }
        withTimeout(2_000) {
            while (connectivity.networkCallbacks == before) delay(10)
            (connectivity.networkCallbacks - before).single().onUnavailable()
            assertEquals(Waiting.WIFI, job.await())
            assertEquals(listOf(60_000), connectivity.timeouts)
            assertEquals(before, connectivity.networkCallbacks)
        }
    }

    @Test fun missingQueueEntriesNeverWakeWifiOnTheWrist() = runBlocking {
        server.install(episode(1, bytes = null), episode(2))
        picks = listOf(2)
        serve(listOf(1))
        assertEquals(Waiting.CHARGER, Downloads.run())
        assertEquals(listOf("GET /api/state"), server.calls)
        assertTrue(connectivity.timeouts.isEmpty())
        assertEquals(Store.context.getString(R.string.waiting_charger), Store.context.note(library))
    }

    @Test fun onTheWristOnlyPicksDownloadAndEachIsReportedOverTheSameWifi() = runBlocking {
        picks = listOf(2, 3)
        serve(listOf(1, 2))
        assertEquals(Waiting.CHARGER, Downloads.run())
        assertEquals(listOf(20_000), connectivity.timeouts)
        assertEquals(listOf(1L), library.missing)
        assertEquals(setOf(2L, 3L), library.reported)
        assertEquals(listOf("""{"downloaded":[2]}""", """{"downloaded":[2,3]}"""), reports)
        assertEquals(listOf("/api/episodes/2", "/audio/2", "/api/watch",
            "/api/episodes/3", "/audio/3", "/api/watch"), Wifi.paths)
    }

    @Test fun theChargerDownloadsTheQueueAfterThePicks() = runBlocking {
        battery.setIsCharging(true)
        picks = listOf(2)
        serve(listOf(1))
        assertEquals(Waiting.CHARGER, Downloads.run(setOf("wrist")))
        assertTrue(server.calls.isEmpty())
        assertEquals(Waiting.CHARGER, Downloads.run())
        assertEquals(listOf(60_000), connectivity.timeouts)
        assertEquals(listOf("GET /audio/2", "GET /audio/1"), server.calls.filter { "/audio/" in it })
        assertEquals(setOf(1L, 2L), library.reported)
    }

    @Test fun unpluggingDuringAPickLeavesTheQueueForTheCharger() = runBlocking {
        battery.setIsCharging(true)
        picks = listOf(2)
        serve(listOf(1)) {
            battery.setIsCharging(false)
            reply("test")
        }
        assertEquals(Waiting.CHARGER, Downloads.run())
        assertEquals(setOf(2L), library.downloaded)
        assertEquals(listOf(1L), library.missing)
        assertFalse(file.exists())
    }

    @Test fun aPickInterruptedByUnpluggingContinuesOnTheWrist() = runBlocking {
        battery.setIsCharging(true)
        picks = listOf(1)
        val release = CountDownLatch(1)
        serve(emptyList()) {
            responseHeaders.set("ETag", "\"v1\"")
            half()
            release.await(5, TimeUnit.SECONDS)
        }
        val job = launch(Dispatchers.IO) { Downloads.run() }
        untilHalf()
        battery.setIsCharging(false)
        job.cancelAndJoin()
        release.countDown()
        assertNull(Downloads.progress.value)
        assertFalse(file.exists())
        val work = WorkManager.getInstance(Store.context).getWorkInfosForUniqueWork("refresh").get().single()
        assertEquals(NetworkType.UNMETERED, work.constraints.requiredNetworkType)
        serve(emptyList()) {
            if (requestHeaders.getFirst("Range") == "bytes=4-") {
                responseHeaders.set("Content-Range", "bytes 4-7/8")
                reply("efgh", 206)
            } else reply("", 400)
        }
        assertEquals(Waiting.CHARGER, Downloads.run(work.tags))
        assertEquals("abcdefgh", file.readText())
        assertEquals(setOf(1L), library.reported)
    }

    @Test fun refreshesDuringADownloadBringTheNewPickNextWithoutInterruptingTheFile() = runBlocking {
        battery.setIsCharging(true)
        val release = CountDownLatch(1)
        serve(listOf(1, 2)) { id ->
            if (id == 1L) {
                half()
                release.await(5, TimeUnit.SECONDS)
                responseBody.write("efgh".toByteArray())
            } else reply("test")
        }
        val listener = Robolectric.buildService(PhoneListener::class.java).get()
        val first = async(Dispatchers.IO) { Downloads.run() }
        untilHalf()
        picks = listOf(3)
        repeat(3) { listener.onMessageReceived(message()) }
        val next = async { Downloads.run(setOf("refresh")) }
        delay(100)
        assertFalse(next.isCompleted)
        release.countDown()
        assertEquals(Waiting.CHARGER, first.await())
        assertEquals(Waiting.CHARGER, next.await())
        assertEquals("abcdefgh", file.readText())
        assertEquals(listOf("GET /audio/1", "GET /audio/3", "GET /audio/2"), server.calls.filter { "/audio/" in it })
        assertEquals(listOf(60_000), connectivity.timeouts)
        assertEquals(3, reports.size)
    }

    private fun worker(tag: String, attempt: Int): DownloadWorker {
        val executor = Executor(Runnable::run)
        val params = WorkerParameters(
            UUID.randomUUID(), Data.EMPTY, listOf(tag), WorkerParameters.RuntimeExtras(), attempt, 0, executor,
            EmptyCoroutineContext, WorkManagerTaskExecutor(executor), DelegatingWorkerFactory(),
            { _, _, _ -> Futures.immediateVoidFuture() }, { _, _, _ -> Futures.immediateVoidFuture() },
        )
        return DownloadWorker(Store.context, params)
    }

    @Test fun aFailedRunIsRepeatedOnceSoAPickThatNeverDownloadsDoesNotDelayOthers() = runBlocking {
        picks = listOf(1)
        serve(emptyList()) { reply("", 404) }
        for (tag in listOf("wrist", "refresh")) {
            assertEquals(Result.retry(), worker(tag, attempt = 0).doWork())
            assertEquals(Result.success(), worker(tag, attempt = 1).doWork())
        }
        assertEquals(4, server.calls.count { it == "GET /audio/1" })
    }

    @Test fun aMissingPickWaitsForWifiSpaceOrARetry() = runBlocking {
        picks = listOf(1)
        serve(emptyList())
        Store.update { it.copy(picked = picks) }
        assertEquals(Store.context.getString(R.string.waiting_wifi), Store.context.note(library))
        space(256)
        assertEquals(Waiting.SPACE, Downloads.run())
        assertEquals(Store.context.getString(R.string.waiting_space), Store.context.note(library))
        space(512)
        serve(emptyList()) { reply("", 503) }
        assertEquals(Waiting.RETRY, Downloads.run())
        assertEquals(Store.context.getString(R.string.waiting_retry), Store.context.note(library))
    }

    @Test fun reportsProgressAndChecksSpaceAgainWhileWriting() = runBlocking {
        val release = CountDownLatch(1)
        halfUntil(release)
        val job = async(Dispatchers.IO) { runCatching { Downloads.download(api, 1) }.exceptionOrNull() }
        untilHalf()
        space(256)
        release.countDown()
        assertTrue(job.await() is Downloads.NoSpace)
        assertNull(Downloads.progress.value)
        assertFalse(file.exists())
    }

    @Test fun restartsWhenAPartialResponseHasADifferentTag() = runBlocking {
        interrupt()
        audio {
            responseHeaders.set("ETag", "\"v2\"")
            if ("Range" in requestHeaders) {
                responseHeaders.set("Content-Range", "bytes 4-7/8")
                reply("more", 206)
            } else reply("changed")
        }
        Downloads.download(api, 1)
        assertEquals("changed", file.readText())
    }

    @Test fun refusesAMisalignedRange() = runBlocking {
        interrupt()
        audio {
            responseHeaders.set("Content-Range", "bytes 3-7/8")
            reply("efgh", 206)
        }
        assertTrue(runCatching { Downloads.download(api, 1) }.isFailure)
        assertFalse(file.exists())
        assertEquals("abcd", part.readText())
    }

    @Test fun usesLastModifiedWhenTheTagIsWeak() = runBlocking {
        val date = "Fri, 01 Jan 2027 01:00:00 GMT"
        audio {
            responseHeaders.set("Last-Modified", date)
            responseHeaders.set("ETag", "W/\"weak\"")
            if (requestHeaders.getFirst("If-Range") == date) {
                responseHeaders.set("Content-Range", "bytes 4-7/8")
                reply("efgh", 206)
            } else half()
        }
        assertTrue(runCatching { Downloads.download(api, 1) }.isFailure)
        Downloads.download(api, 1)
        assertEquals("abcdefgh", file.readText())
    }
}
