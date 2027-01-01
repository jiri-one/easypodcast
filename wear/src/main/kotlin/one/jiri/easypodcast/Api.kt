package one.jiri.easypodcast

import android.net.Network
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.Dispatchers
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
data class Snapshot(val serverId: String, val episodes: List<EpisodeState>, val queue: Queue?)

@Serializable
private data class Position(val state: EpisodeState?)

@Serializable
private data class Changes(val serverId: String, val episodes: List<EpisodeState>)

@Serializable
data class Receipt(
    val serverId: String,
    val episodes: List<EpisodeState>?,
    val unknown: List<Long>,
    val future: List<Long>,
)

@Serializable
private data class Identity(val serverId: String)

class ServerChanged(val id: String) : IOException()

class Api(val session: Session, val network: Network? = null) {
    suspend fun state(etag: String?): Pair<Snapshot, String?>? {
        val response = request("state", etag = etag) ?: return null
        val snapshot = json.decodeFromString<Snapshot>(response.first)
        checkIdentity(snapshot.serverId)
        return snapshot to response.second
    }

    suspend fun send(states: List<EpisodeState>): Receipt {
        val body = json.encodeToString(Changes(session.serverId, states))
        val receipt = json.decodeFromString<Receipt>(request("state", body)!!.first)
        checkIdentity(receipt.serverId)
        return receipt
    }

    suspend fun episode(id: Long) =
        json.decodeFromString<Details>(request("episodes/$id")!!.first).also { require(it.id == id) }

    suspend fun podcasts() = json.decodeFromString<List<Podcast>>(request("podcasts")!!.first)

    suspend fun position(id: Long) =
        json.decodeFromString<Position>(request("episodes/$id/state")!!.first).state?.takeIf { it.episodeId == id }

    suspend fun logout() {
        request("logout", "")
    }

    private fun checkIdentity(id: String) {
        require(id.isNotBlank())
        if (id != session.serverId) throw ServerChanged(id)
    }

    private suspend fun request(path: String, body: String? = null, etag: String? = null): Pair<String, String?>? {
        val url = URL("${session.serverUrl}/api/$path")
        return http(network, url) {
            setRequestProperty("Authorization", "Bearer ${requireNotNull(session.token)}")
            if (etag != null) setRequestProperty("If-None-Match", etag)
            if (body != null) {
                requestMethod = "POST"
                setRequestProperty("Content-Type", "application/json")
                doOutput = true
                outputStream.use { it.write(body.encodeToByteArray()) }
            }
            when (responseCode) {
                200 -> inputStream.bufferedReader().use { it.readText() } to getHeaderField("ETag")
                204 -> null
                304 -> if (etag != null) null else throw IOException()
                401 -> {
                    Store.update {
                        if (it.session == session) it.copy(session = session.copy(token = null)) else it
                    }
                    throw IOException()
                }
                409 -> {
                    val error = errorStream.bufferedReader().use { it.readText() }
                    checkIdentity(json.decodeFromString<Identity>(error).serverId)
                    throw IOException()
                }
                else -> throw IOException()
            }
        }
    }
}

// DNS and even disconnect() can block longer than the entire pre-play check.
suspend fun <T> http(network: Network?, url: URL, read: HttpURLConnection.() -> T): T =
    suspendCancellableCoroutine { result ->
        Dispatchers.IO.dispatch(result.context) {
            try {
                val connection = (network?.openConnection(url) ?: url.openConnection()) as HttpURLConnection
                result.invokeOnCancellation {
                    Dispatchers.IO.dispatch(result.context) { connection.disconnect() }
                }
                try {
                    if (!result.isActive) return@dispatch
                    connection.instanceFollowRedirects = false
                    connection.connectTimeout = 5_000
                    connection.readTimeout = 10_000
                    connection.useCaches = false
                    result.resumeWith(runCatching { connection.read() })
                } finally {
                    connection.disconnect()
                }
            } catch (e: Exception) {
                if (result.isActive) result.resumeWithException(e)
            }
        }
    }
