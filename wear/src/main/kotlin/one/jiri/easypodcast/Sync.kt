package one.jiri.easypodcast

import android.content.Context
import android.net.Network
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import kotlin.time.Instant
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withTimeoutOrNull

object Sync {
    private val lock = Mutex()
    private val unsent get() = Store.library.value.episodes.filter { it.unsent }.map { it.state }

    fun report() {
        CoroutineScope(Dispatchers.IO).launch { send() }
    }

    suspend fun send() = run(null) { push(it) }

    suspend fun sync(network: Network? = null) = run(network) {
        push(it)
        fetch(it)
    }

    /** Returns whether everything went through. What stays unsent waits for a network. */
    private suspend fun run(network: Network?, exchange: suspend (Api) -> Unit): Boolean = lock.withLock {
        val session = Store.library.value.session
        if (session?.token == null) return false
        val done = attempt {
            try {
                exchange(Api(session, network))
                true
            } catch (e: ServerChanged) {
                replaceSession(session.copy(serverId = e.id))
                false
            }
        }
        if (unsent.isNotEmpty()) {
            val job = OneTimeWorkRequestBuilder<SendWorker>()
                .setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build())
                .build()
            WorkManager.getInstance(Store.context).enqueueUniqueWork("send", ExistingWorkPolicy.KEEP, job)
        }
        done == true
    }

    private suspend fun push(api: Api) {
        val sent = unsent
        if (sent.isEmpty()) return
        val receipt = api.send(sent)
        val stored = receipt.episodes.associateBy { it.episodeId }
        update(api) { library ->
            library.copy(
                episodes = library.episodes.map {
                    when {
                        it.state !in sent -> it
                        it.id in receipt.future -> it.copy(state = it.state.copy(updatedAt = now()))
                        else -> it.copy(unsent = false).merge(stored[it.id])
                    }
                },
            )
        }
    }

    private suspend fun fetch(api: Api) {
        val before = Store.library.value
        val known = before.episodes.map { it.id }
        // An episode that moved up in the queue is new to the watch even when nothing has changed on the server.
        val (snapshot, etag) = api.state(before.etag.takeIf { known.containsAll(before.wanted) }) ?: return
        val remote = snapshot.episodes.associateBy { it.episodeId }
        val states = remote + before.episodes.associate { it.id to it.merge(remote[it.id]).state }
        val queue = snapshot.queue?.episodeIds.orEmpty().filter { states[it]?.finished != true }
        val added = (wanted(states.values, queue) - known).map { api.episode(it) }
        val podcasts = if (added.isEmpty()) emptyMap() else api.podcasts().associate { it.id to it.title }
        update(api) { library ->
            val episodes = library.episodes.map { it.merge(remote[it.id]) } + added.map {
                Episode(
                    it.id,
                    it.title,
                    podcasts[it.podcastId].orEmpty(),
                    it.durationS?.times(1000),
                    remote[it.id] ?: EpisodeState(it.id, 0, "", null, Instant.DISTANT_PAST),
                )
            }
            Downloads.cleaned(library.copy(etag = etag, queue = queue, episodes = episodes))
        }
    }

    /** Waits two seconds at most. Without an answer the local position counts. */
    suspend fun freshState(id: Long) {
        val session = Store.library.value.session
        if (session?.token == null) return
        val api = Api(session)
        val remote = attempt { withTimeoutOrNull(2_000) { api.position(id) } } ?: return
        update(api) { library -> Downloads.cleaned(library.change(id) { it.merge(remote) }) }
    }

    /** Another sign-in meanwhile makes the answer worthless. */
    private fun update(api: Api, change: (Library) -> Library) =
        Store.update { if (it.session == api.session) change(it) else it }
}

/** Episodes, positions and files belong to one server. */
fun replaceSession(session: Session) = Store.update {
    if (it.session?.serverId == session.serverId) it.copy(session = session) else Downloads.cleaned(Library(session))
}

class SendWorker(context: Context, params: WorkerParameters) : CoroutineWorker(context, params) {
    override suspend fun doWork(): Result {
        Sync.send()
        val library = Store.library.value
        return if (library.signedIn && library.episodes.any { it.unsent }) Result.retry() else Result.success()
    }
}
