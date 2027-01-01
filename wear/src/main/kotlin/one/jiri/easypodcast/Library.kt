package one.jiri.easypodcast

import android.content.Context
import android.content.SharedPreferences
import androidx.core.content.edit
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

/** The token is null once the server refused it. The rest then still tells whose episodes these are. */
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
    /** Often wrong. The state has the duration measured by a player. */
    val feedDurationMs: Long?,
    val state: EpisodeState,
    val unsent: Boolean = false,
    /** The size of the downloaded file, null until it is complete. */
    val bytes: Long? = null,
) {
    val finished get() = state.status.isNotEmpty()
    val durationMs get() = state.durationMs ?: feedDurationMs
}

/** Why missing episodes did not download the last time. */
enum class Waiting { CHARGER, WIFI, SPACE, RETRY }

/** Everything the watch keeps. */
@Serializable
data class Library(
    val session: Session? = null,
    val etag: String? = null,
    /** The queue as shown, without finished episodes. */
    val queue: List<Long> = emptyList(),
    val episodes: List<Episode> = emptyList(),
    val waiting: Waiting = Waiting.CHARGER,
) {
    val signedIn get() = session?.token != null

    val wanted: List<Long>
        get() {
            val newest = episodes.filter { it.state.inProgress }.maxByOrNull { it.state.updatedAt }
            val finished = episodes.filter { it.finished }.map { it.id }.toSet()
            return (listOfNotNull(newest?.id) + queue - finished).distinct().take(3)
        }

    val missing get() = wanted.filter { id -> episodes.none { it.id == id && it.bytes != null } }

    /** In the order of the list, so the first one is the one to continue with. */
    val playable: List<Episode>
        get() {
            val (started, others) =
                episodes.filter { it.bytes != null && !it.finished }.partition { it.state.inProgress }
            return started.sortedByDescending { it.state.updatedAt } +
                others.sortedBy { (queue + it.id).indexOf(it.id) }
        }
}

/** The only copy of the library in the process, saved after every change. */
object Store {
    private lateinit var saved: SharedPreferences
    private val current = MutableStateFlow(Library())
    val library = current.asStateFlow()

    fun open(context: Context) {
        saved = context.getSharedPreferences("library", Context.MODE_PRIVATE)
        current.value = saved.getString("library", null)?.let(json::decodeFromString) ?: Library()
    }

    @Synchronized
    fun update(change: (Library) -> Library) {
        current.value = change(current.value)
        saved.edit { putString("library", json.encodeToString(current.value)) }
    }
}
