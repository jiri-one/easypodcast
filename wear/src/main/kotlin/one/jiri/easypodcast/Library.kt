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
    val finished get() = status.isNotEmpty()
    val inProgress get() = !finished && positionMs >= 10_000
}

@Serializable
data class Episode(
    val id: Long,
    val title: String,
    val podcast: String,
    val feedDurationMs: Long?,
    val state: EpisodeState,
    val unsent: Boolean = false,
    val bytes: Long? = null,
) {
    val finished get() = state.finished
    val durationMs get() = state.durationMs ?: feedDurationMs

    /** Nothing from outside moves the episode that plays. */
    fun merge(remote: EpisodeState?) =
        if (remote == null || remote.updatedAt <= state.updatedAt || id == Store.playing) this
        else copy(state = remote, unsent = false)

    fun record(positionMs: Long, durationMs: Long?, ended: Boolean = false): Episode {
        if (finished || !ended && positionMs == state.positionMs) return this
        val next = EpisodeState(
            id,
            positionMs = if (ended) 0 else positionMs,
            status = if (ended) "played" else "",
            durationMs = durationMs ?: state.durationMs,
            updatedAt = maxOf(now(), state.updatedAt + 1.milliseconds),
        )
        return copy(state = next, unsent = true, bytes = if (ended) null else bytes)
    }
}

fun now() = Instant.fromEpochMilliseconds(System.currentTimeMillis())

fun wanted(states: Collection<EpisodeState>, queue: List<Long>, picked: List<Long>): List<Long> {
    val newest = states.filter { it.inProgress }.maxByOrNull { it.updatedAt }
    val finished = states.filter { it.finished }.map { it.episodeId }.toSet()
    val automatic = (listOfNotNull(newest?.episodeId) + queue - finished).distinct().take(3)
    return (picked - finished + automatic).distinct()
}

enum class Waiting(val note: Int) {
    CHARGER(R.string.waiting_charger),
    WIFI(R.string.waiting_wifi),
    SPACE(R.string.waiting_space),
    RETRY(R.string.waiting_retry),
}

@Serializable
data class Library(
    val session: Session? = null,
    val etag: String? = null,
    val queue: List<Long> = emptyList(),
    val episodes: List<Episode> = emptyList(),
    val waiting: Waiting = Waiting.CHARGER,
    val picked: List<Long> = emptyList(),
    val reported: Set<Long>? = null,
    val lastPlayed: Long? = null,
) {
    val signedIn get() = session?.token != null

    val wanted get() = wanted(episodes.map { it.state }, queue, picked)

    val downloaded get() = episodes.filter { it.bytes != null }.map { it.id }.toSet()

    val missing get() = wanted - downloaded

    val playable: List<Episode>
        get() {
            val ready = episodes.filter { it.bytes != null && !it.finished }.associateBy { it.id }
            val started = ready.values.filter { it.state.inProgress }.sortedByDescending { it.state.updatedAt }
            val last = started.find { it.id == lastPlayed }
            val picks = started.filter { it.id in picked } + picked.mapNotNull(ready::get)
            return (listOfNotNull(last) + picks + started + queue.mapNotNull(ready::get) + ready.values).distinct()
        }

    val listed: List<Episode>
        get() {
            var left = 3
            return playable.filter { it.id in picked || left-- > 0 }
        }

    /** Whole episodes and the beginnings of the missing ones. */
    val files
        get() =
            episodes.filter { it.bytes != null }.map { "${it.id}" } +
                missing.flatMap { listOf("$it.part", "$it.validator") }

    fun change(id: Long, edit: (Episode) -> Episode) =
        copy(episodes = episodes.map { if (it.id == id) edit(it) else it })

    /** Without the episodes and files nobody needs. */
    fun cleaned(lowSpace: Boolean = false): Library {
        val wanted = wanted
        // An unwanted episode waits for its replacement, so there is always something to play.
        val onlyWanted = lowSpace || missing.isEmpty()
        val finished = episodes.filter { it.finished }.map { it.id }.toSet()
        return copy(
            queue = queue - finished,
            picked = picked - finished,
            episodes = episodes.mapNotNull {
                when {
                    it.id == Store.loaded -> it
                    !it.finished && (it.id in wanted || !onlyWanted && it.bytes != null) -> it
                    it.unsent -> it.copy(bytes = null)
                    else -> null
                }
            },
        )
    }
}

object Store {
    lateinit var context: Context
        private set
    private lateinit var saved: SharedPreferences
    private val current = MutableStateFlow(Library())
    val library = current.asStateFlow()

    val directory get() = File(context.filesDir, "episodes")
    fun file(id: Long) = File(directory, "$id")

    /** The episode in the player; its file must stay. */
    @Volatile var loaded: Long? = null
    @Volatile var playing: Long? = null

    fun open(context: Context) {
        this.context = context.applicationContext
        saved = context.getSharedPreferences("library", Context.MODE_PRIVATE)
        current.value = saved.getString("library", null)?.let(json::decodeFromString) ?: Library()
    }

    @Synchronized
    fun update(change: (Library) -> Library) {
        val next = change(current.value)
        if (next == current.value) return
        current.value = next
        saved.edit().putString("library", json.encodeToString(next)).apply()
        val files = next.files
        directory.listFiles()?.filter { it.name !in files }?.forEach(File::delete)
    }
}
