package one.jiri.easypodcast

import android.net.ConnectivityManager
import com.sun.net.httpserver.HttpExchange
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.time.measureTime
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.*
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.shadows.ShadowStatFs

@RunWith(RobolectricTestRunner::class)
class DownloadsTest {
    @get:Rule val server = FakeServer()
    @get:Rule val publisher = FakeServer()
    private val api get() = Api(server.session)
    private val file get() = Store.file(1)
    private val part get() = File(Store.directory, "1.part")
    private val saved get() = Store.library.value.episodes.first()

    @Before fun init() {
        server.install(episode(1, bytes = null))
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

    private suspend fun interrupt(validator: String = "\"v1\"") {
        audio {
            responseHeaders.set("ETag", validator)
            sendResponseHeaders(200, 8)
            responseBody.write("abcd".toByteArray())
            responseBody.flush()
        }
        assertTrue(runCatching { Downloads.download(api, 1) }.isFailure)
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
        Downloads.cleanup()
        assertFalse(part.exists())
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
        assertEquals(server.url + "/audio/1", saved.url)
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
        Downloads.cleanup()
        assertFalse(Store.file(2).exists())
        assertFalse(Store.file(5).exists())
        assertFalse(stale.exists())
        assertTrue(Store.file(3).exists())
        file.writeText("audio")
        Store.update { it.change(1) { episode -> episode.copy(bytes = 5) } }
        Downloads.cleanup()
        assertTrue(file.exists())
        assertFalse(Store.file(3).exists())
        assertTrue(Store.file(4).exists())
        Store.loaded = null
        Downloads.cleanup()
        assertFalse(Store.file(4).exists())
        assertEquals(listOf(1L), Store.library.value.playable.map { it.id })
    }

    @Test fun cancellationReturnsBeforeTheNextByteAndNeverInstallsTheFile() = runBlocking {
        val blocked = CountDownLatch(1)
        audio {
            sendResponseHeaders(200, 8)
            responseBody.write("half".toByteArray())
            responseBody.flush()
            blocked.await(4, TimeUnit.SECONDS)
            responseBody.write("more".toByteArray())
        }
        val download = launch(Dispatchers.IO) { Downloads.download(api, 1) }
        withTimeout(2_000) {
            while (Downloads.progress.value != 50) delay(10)
        }
        val time = measureTime { download.cancelAndJoin() }
        blocked.countDown()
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
        server.answer = { snapshot(listOf(1)) }
        val connectivity = shadowOf(Store.context.getSystemService(ConnectivityManager::class.java))
        val before = connectivity.networkCallbacks.toSet()
        val job = async { Downloads.run() }
        withTimeout(2_000) {
            while (connectivity.networkCallbacks == before) delay(10)
            (connectivity.networkCallbacks - before).single().onUnavailable()
            assertEquals(Waiting.WIFI, job.await())
            assertEquals(before, connectivity.networkCallbacks)
        }
    }

    @Test fun reportsProgressAndChecksSpaceAgainWhileWriting() = runBlocking {
        val release = CountDownLatch(1)
        audio {
            sendResponseHeaders(200, 8)
            responseBody.write("half".toByteArray())
            responseBody.flush()
            release.await(3, TimeUnit.SECONDS)
            responseBody.write("more".toByteArray())
        }
        val job = async(Dispatchers.IO) { runCatching { Downloads.download(api, 1) }.exceptionOrNull() }
        withTimeout(2_000) {
            while (Downloads.progress.value != 50) delay(10)
        }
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
                reply("more", 206)
            } else {
                sendResponseHeaders(200, 8)
                responseBody.write("half".toByteArray())
                responseBody.flush()
            }
        }
        assertTrue(runCatching { Downloads.download(api, 1) }.isFailure)
        Downloads.download(api, 1)
        assertEquals("halfmore", file.readText())
    }
}
