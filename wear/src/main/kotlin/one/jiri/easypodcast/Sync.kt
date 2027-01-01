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

    suspend fun send() = run(null, pull = false)

    suspend fun sync(network: Network? = null) = run(network, pull = true)

    private suspend fun run(network: Network?, pull: Boolean): Boolean = lock.withLock {
        val session = Store.library.value.session
        if (session?.token == null) return false
        val api = Api(session, network)
        val done = attempt {
            push(api)
            reportFiles(api)
            if (pull && Store.library.value.session == session) fetch(api)
        } != null
        if (unsent.isNotEmpty()) {
            val job = OneTimeWorkRequestBuilder<SendWorker>()
                .setConstraints(Constraints(NetworkType.CONNECTED))
                .build()
            WorkManager.getInstance(Store.context).enqueueUniqueWork("send", ExistingWorkPolicy.KEEP, job)
        }
        done && Store.library.value.session == session
    }

    // Otherwise a concurrent position update could report the download over Bluetooth.
    suspend fun downloaded(api: Api, install: (Library) -> Library) = lock.withLock {
        api.update(install)
        reportFiles(api)
    }

    private suspend fun reportFiles(api: Api) {
        val library = Store.library.value
        val files = library.downloaded
        if (library.session != api.session || library.reported == files) return
        attempt {
            api.report(files)
            api.update { it.copy(reported = files) }
        }
    }

    private suspend fun push(api: Api) {
        val sent = unsent
        if (sent.isEmpty()) return
        val receipt = api.send(sent)
        val stored = receipt.episodes.associateBy { it.episodeId }
        api.update { library ->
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
        val picked = snapshot.watch?.picked.orEmpty().filter { states[it]?.finished != true }
        val added = (wanted(states.values, queue, picked) - known).map { api.episode(it) }
        val podcasts = if (added.isEmpty()) emptyMap() else api.podcasts().associate { it.id to it.title }
        api.update { library ->
            val episodes = library.episodes.map { it.merge(remote[it.id]) } + added.map {
                Episode(
                    it.id,
                    it.title,
                    podcasts[it.podcastId].orEmpty(),
                    it.durationS?.times(1000),
                    remote[it.id] ?: EpisodeState(it.id, 0, "", null, Instant.DISTANT_PAST),
                )
            }
            library.copy(
                etag = etag,
                queue = queue,
                picked = picked,
                lastPlayed = library.lastPlayed.takeIf { library.picked.containsAll(picked) },
                episodes = episodes,
            ).cleaned()
        }
        if (Store.library.value.downloaded != before.downloaded) reportFiles(api)
    }

    /** Waits two seconds at most. Without an answer the local position counts. */
    suspend fun freshState(id: Long) {
        val session = Store.library.value.session
        if (session?.token == null) return
        val api = Api(session)
        val remote = attempt { withTimeoutOrNull(2_000) { api.position(id) } } ?: return
        api.update { library -> library.change(id) { it.merge(remote) }.cleaned() }
    }
}

class SendWorker(context: Context, params: WorkerParameters) : CoroutineWorker(context, params) {
    override suspend fun doWork(): Result {
        Sync.send()
        val library = Store.library.value
        return if (library.signedIn && library.episodes.any { it.unsent }) Result.retry() else Result.success()
    }
}
