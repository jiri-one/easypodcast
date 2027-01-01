package one.jiri.easypodcast

import android.content.Context
import android.content.SharedPreferences
import java.io.File
import kotlin.time.Duration.Companion.milliseconds
import kotlin.time.Instant
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.serialization.ExperimentalSerializationApi
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonNamingStrategy

@OptIn(ExperimentalSerializationApi::class)
val json = Json {
    namingStrategy = JsonNamingStrategy.SnakeCase
    ignoreUnknownKeys = true
}

// The server still owns the episodes after a 401.
@Serializable
data class Session(val serverUrl: String, val token: String?, val serverId: String)

@Serializable
data class EpisodeState(
    val episodeId: Long,
    val positionMs: Long,
    val status: String,
    val durationMs: Long?,
    val updatedAt: Instant,
) {
    val inProgress get() = status.isEmpty() && positionMs >= 10_000
}

@Serializable
data class Episode(
    val id: Long,
    val title: String,
    val podcast: String,
    val url: String,
    val feedDurationMs: Long?,
    val state: EpisodeState,
    val unsent: Boolean = false,
    val bytes: Long? = null,
    val podcastId: Long? = null,
    // A newer remote position can arrive before the last local one was acknowledged.
    val superseded: EpisodeState? = null,
) {
    val finished get() = state.status.isNotEmpty()
    val durationMs get() = state.durationMs ?: feedDurationMs
    val pending get() = if (unsent) superseded ?: state else null

    fun merge(remote: EpisodeState?): Episode =
        if (remote != null && remote.updatedAt > state.updatedAt) copy(state = remote, superseded = pending) else this

    fun record(positionMs: Long, durationMs: Long?, ended: Boolean = false): Episode {
        if (finished || (!ended && state.positionMs == positionMs)) return this
        val next = EpisodeState(
            id,
            if (ended) 0 else positionMs,
            if (ended) "played" else "",
            durationMs ?: state.durationMs,
            maxOf(now(), state.updatedAt + 1.milliseconds),
        )
        return copy(state = next, unsent = true, superseded = null)
    }
}

fun now() = Instant.fromEpochMilliseconds(System.currentTimeMillis())

fun wanted(states: Collection<EpisodeState>, queue: List<Long>): List<Long> {
    val newest = states.filter { it.inProgress }.maxByOrNull { it.updatedAt }
    val finished = states.filter { it.status.isNotEmpty() }.map { it.episodeId }.toSet()
    return (listOfNotNull(newest?.episodeId) + queue - finished).distinct().take(3)
}

enum class Waiting { CHARGER, WIFI, SPACE, RETRY }

@Serializable
data class Queue(val episodeIds: List<Long>, val updatedAt: Instant)

@Serializable
data class Library(
    val session: Session? = null,
    val etag: String? = null,
    val queue: List<Long> = emptyList(),
    val episodes: List<Episode> = emptyList(),
    val waiting: Waiting = Waiting.CHARGER,
    // A status change can restore a hidden episode without changing the queue.
    val serverQueue: Queue? = null,
) {
    val signedIn get() = session?.token != null

    val wanted get() = wanted(episodes.map { it.state }, queue)

    val missing get() = wanted.filter { id -> episodes.none { it.id == id && it.bytes != null } }

    fun change(id: Long, edit: (Episode) -> Episode) =
        copy(episodes = episodes.map { if (it.id == id) edit(it) else it })

    val playable: List<Episode>
        get() {
            val (started, others) =
                episodes.filter { it.bytes != null && !it.finished }.partition { it.state.inProgress }
            return started.sortedByDescending { it.state.updatedAt } +
                others.sortedBy { (queue + it.id).indexOf(it.id) }
        }
}

object Store {
    lateinit var context: Context
        private set
    val directory get() = File(context.filesDir, "episodes")
    fun file(id: Long) = File(directory, id.toString())

    @Volatile var loaded: Long? = null
    @Volatile var playing: Long? = null
    private lateinit var saved: SharedPreferences
    private val current = MutableStateFlow(Library())
    val library = current.asStateFlow()

    fun open(context: Context) {
        this.context = context.applicationContext
        saved = context.getSharedPreferences("library", Context.MODE_PRIVATE)
        current.value = saved.getString("library", null)?.let(json::decodeFromString) ?: Library()
    }

    @Synchronized
    fun update(commit: Boolean = false, change: (Library) -> Library) {
        val old = current.value
        val next = change(old)
        if (next == old) return
        val edit = saved.edit().putString("library", json.encodeToString(next))
        if (commit) check(edit.commit()) else edit.apply()
        if (old.session?.serverId != next.session?.serverId) {
            loaded = null
            playing = null
            directory.listFiles()?.forEach { it.delete() }
        }
        current.value = next
    }
}
