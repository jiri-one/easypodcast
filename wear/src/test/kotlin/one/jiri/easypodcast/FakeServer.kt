package one.jiri.easypodcast

import androidx.work.Configuration
import androidx.work.WorkManager
import com.sun.net.httpserver.HttpExchange
import com.sun.net.httpserver.HttpServer
import java.net.InetSocketAddress
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.Executors
import org.junit.rules.ExternalResource

val work get() = WorkManager.getInstance(Store.context)

fun jobs(name: String) = work.getWorkInfosForUniqueWork(name).get()

class FakeServer : ExternalResource() {
    private val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
    private val threads = Executors.newCachedThreadPool()
    val url = "http://127.0.0.1:${server.address.port}"
    val session = Session(url, "watch", "server")
    val calls = CopyOnWriteArrayList<String>()
    val reports = CopyOnWriteArrayList<String>()
    @Volatile var reportStatus = 204
    @Volatile var answer: HttpExchange.() -> Unit = { reply("", 500) }

    override fun before() {
        if (!WorkManager.isInitialized()) WorkManager.initialize(Store.context, Configuration.Builder().build())
        // Robolectric reuses the WorkManager database between tests.
        work.cancelAllWorkByTag(DownloadWorker::class.java.name).result.get()
        work.pruneWork().result.get()
        server.executor = threads
        server.createContext("/") { exchange ->
            exchange.use {
                calls += "${it.requestMethod} ${it.requestURI.path}"
                if (it.requestURI.path == "/api/watch") {
                    reports += it.requestBody.reader().readText()
                    it.reply("", reportStatus)
                } else it.answer()
            }
        }
        server.start()
    }

    override fun after() {
        server.stop(0)
        threads.shutdownNow()
    }

    fun install(vararg episodes: Episode, queue: List<Long> = episodes.map { it.id }, picked: List<Long> = emptyList()) {
        val library = Library(session = session, episodes = episodes.toList(), queue = queue, picked = picked)
        Store.update { library.copy(reported = library.downloaded) }
    }

    fun details(id: Long) =
        """{"id":$id,"podcast_title":"News","title":"Test $id","enclosure_url":"$url/audio/$id","duration_s":60}"""
}

fun HttpExchange.reply(body: String, status: Int = 200) {
    val bytes = body.encodeToByteArray()
    sendResponseHeaders(status, if (bytes.isEmpty()) -1 else bytes.size.toLong())
    responseBody.write(bytes)
}

fun HttpExchange.snapshot(
    ids: List<Long>,
    vararg states: EpisodeState,
    serverId: String = "server",
    picked: List<Long>? = null,
) {
    responseHeaders.set("ETag", "\"2\"")
    val queue = if (ids.isEmpty()) null else Queue(ids)
    reply(json.encodeToString(Snapshot(serverId, states.toList(), queue, picked?.let(::WatchEpisodes))))
}

fun HttpExchange.position(state: EpisodeState?) = reply("""{"state":${json.encodeToString(state)}}""")
