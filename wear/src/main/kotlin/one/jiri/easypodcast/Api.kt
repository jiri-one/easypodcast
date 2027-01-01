package one.jiri.easypodcast

import android.net.Network
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.asExecutor
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.serialization.Serializable

@Serializable
data class Details(
    val id: Long,
    val podcastId: Long,
    val title: String,
    val enclosureUrl: String,
    val durationS: Long? = null,
)

@Serializable
data class Podcast(val id: Long, val title: String)

@Serializable
data class Queue(val episodeIds: List<Long>)

@Serializable
data class WatchEpisodes(val picked: List<Long>)

@Serializable
data class Snapshot(
    val serverId: String,
    val episodes: List<EpisodeState>,
    val queue: Queue?,
    val watch: WatchEpisodes? = null,
)

@Serializable
private data class Position(val state: EpisodeState?)

@Serializable
private data class Changes(val serverId: String, val episodes: List<EpisodeState>)

@Serializable
data class Receipt(val episodes: List<EpisodeState>, val future: List<Long>)

@Serializable
private data class Identity(val serverId: String)

class Api(val session: Session, val network: Network? = null) {
    /** Another sign-in meanwhile makes the answer worthless. */
    fun update(change: (Library) -> Library) = Store.update { if (it.session == session) change(it) else it }

    /** The state with its ETag, or null when the given one is still valid. */
    suspend fun state(etag: String?): Pair<Snapshot, String?>? {
        val (body, newEtag) = request("state", etag = etag) ?: return null
        val snapshot = json.decodeFromString<Snapshot>(body)
        if (snapshot.serverId != session.serverId) startOver(snapshot.serverId)
        return snapshot to newEtag
    }

    suspend fun send(states: List<EpisodeState>) =
        json.decodeFromString<Receipt>(read("state", json.encodeToString(Changes(session.serverId, states))))

    suspend fun report(downloaded: Set<Long>) {
        request("watch", json.encodeToString(mapOf("downloaded" to downloaded)), method = "PUT")
    }

    suspend fun episode(id: Long) = json.decodeFromString<Details>(read("episodes/$id"))

    suspend fun podcasts() = json.decodeFromString<List<Podcast>>(read("podcasts"))

    suspend fun position(id: Long) = json.decodeFromString<Position>(read("episodes/$id/state")).state

    suspend fun logout() {
        read("logout", "")
    }

    /** Episodes, positions and files belong to one server. */
    private fun startOver(serverId: String): Nothing {
        update { Library(session.copy(serverId = serverId)) }
        throw IOException("Another server")
    }

    private suspend fun read(path: String, body: String? = null) = request(path, body)!!.first

    private suspend fun request(
        path: String,
        body: String? = null,
        etag: String? = null,
        method: String = "POST",
    ): Pair<String, String?>? =
        http(network, URL("${session.serverUrl}/api/$path")) {
            setRequestProperty("Authorization", "Bearer ${session.token}")
            if (etag != null) setRequestProperty("If-None-Match", etag)
            if (body != null) {
                requestMethod = method
                doOutput = true
                setRequestProperty("Content-Type", "application/json")
                outputStream.use { it.write(body.encodeToByteArray()) }
            }
            when (responseCode) {
                200, 204 -> inputStream.reader().readText() to getHeaderField("ETag")
                304 -> null
                401 -> {
                    update { it.copy(session = session.copy(token = null)) }
                    throw IOException("HTTP 401")
                }
                409 -> startOver(json.decodeFromString<Identity>(errorStream.reader().readText()).serverId)
                else -> throw IOException("HTTP $responseCode")
            }
        }
}

private val io = Dispatchers.IO.asExecutor()

/** Returns at once when cancelled, although a DNS query and even disconnect() can block for long. */
suspend fun <T> http(network: Network?, url: URL, talk: HttpURLConnection.() -> T): T =
    suspendCancellableCoroutine { result ->
        io.execute {
            result.resumeWith(
                runCatching {
                    val connection = (network?.openConnection(url) ?: url.openConnection()) as HttpURLConnection
                    result.invokeOnCancellation { io.execute(connection::disconnect) }
                    connection.instanceFollowRedirects = false
                    connection.connectTimeout = 5_000
                    connection.readTimeout = 10_000
                    try {
                        connection.talk()
                    } finally {
                        connection.disconnect()
                    }
                },
            )
        }
    }

inline fun <T> attempt(action: () -> T): T? =
    try {
        action()
    } catch (e: CancellationException) {
        throw e
    } catch (_: Exception) {
        null
    }
