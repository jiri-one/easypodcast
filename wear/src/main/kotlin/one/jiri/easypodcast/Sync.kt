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
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withTimeoutOrNull

object Sync {
    private val lock = Mutex()

    fun report() {
        CoroutineScope(Dispatchers.IO).launch { send() }
    }

    suspend fun send() = run(null, pull = false)

    suspend fun sync(network: Network? = null) = run(network, pull = true)

    private suspend fun run(network: Network?, pull: Boolean): Boolean = lock.withLock {
        try {
            repeat(2) { attempt ->
                val library = Store.library.value
                if (!library.signedIn) return false
                val api = Api(library.session!!, network)
                try {
                    val pending = library.episodes.mapNotNull { it.pending }
                    if (pending.isNotEmpty()) push(api, pending)
                    if (pull || attempt > 0) fetch(api) else Downloads.cleanup()
                    return true
                } catch (e: ServerChanged) {
                    Store.update {
                        if (it.session != api.session) it else Library(session = api.session.copy(serverId = e.id))
                    }
                }
            }
            false
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            false
        } finally {
            val library = Store.library.value
            if (library.signedIn && library.episodes.any { it.unsent }) {
                val job = OneTimeWorkRequestBuilder<SendWorker>()
                    .setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build())
                    .build()
                WorkManager.getInstance(Store.context).enqueueUniqueWork("send", ExistingWorkPolicy.KEEP, job)
            }
        }
    }

    private suspend fun push(api: Api, sent: List<EpisodeState>) {
        val result = api.send(sent)
        val replies = result.episodes.orEmpty().associateBy { it.episodeId }
        Store.update { library ->
            if (library.session != api.session) return@update library
            library.copy(episodes = library.episodes.map { episode ->
                val change = episode.pending
                val id = episode.id
                if (change == null || change !in sent) return@map episode
                when {
                    id in result.future -> {
                        val repaired = change.copy(updatedAt = now())
                        if (episode.superseded == null) episode.copy(state = repaired)
                        else episode.copy(superseded = repaired)
                    }
                    id in result.unknown -> episode.copy(unsent = false, superseded = null)
                    else -> {
                        val reply = requireNotNull(replies[id])
                        require(reply.updatedAt >= change.updatedAt)
                        val state = if (id != Store.playing && reply.updatedAt > episode.state.updatedAt) {
                            reply
                        } else episode.state
                        episode.copy(state = state, unsent = false, superseded = null)
                    }
                }
            })
        }
    }

    private suspend fun fetch(api: Api) {
        val before = Store.library.value
        check(before.session == api.session)
        // A queue entry outside the previous three has no saved state.
        val unknown = before.wanted.any { id -> before.episodes.none { it.id == id } }
        val (snapshot, etag) = api.state(if (unknown) null else before.etag) ?: return
        val remote = snapshot.episodes.associateBy { it.episodeId }
        val saved = before.serverQueue
        val order = snapshot.queue?.takeIf { saved == null || it.updatedAt > saved.updatedAt } ?: saved
        val queue = order?.episodeIds.orEmpty()
        val names = before.episodes.associate { it.podcastId to it.podcast }.toMutableMap()
        val added = mutableListOf<Episode>()
        while (true) {
            var needed = emptyList<Long>()
            Store.update { current ->
                check(current.session == api.session)
                val playing = Store.playing
                val episodes = current.episodes.map {
                    if (it.id == playing) it else it.merge(remote[it.id])
                } + added
                val states = remote + episodes.associate { it.id to it.state }
                needed = wanted(states.values, queue) - episodes.map { it.id }.toSet()
                // Playback may have made room for another queue entry during the previous request.
                if (needed.isNotEmpty()) return@update current
                val visible = queue.filter { states[it]?.status.isNullOrEmpty() }
                val skipped = playing != null && remote[playing] != states[playing] && playing in remote
                val next = current.copy(
                    episodes = episodes,
                    queue = visible,
                    serverQueue = order,
                    etag = if (skipped) current.etag else etag,
                )
                Downloads.cleaned(next)
            }
            if (needed.isEmpty()) return
            val details = needed.map { api.episode(it) }
            if (details.any { it.podcastId !in names }) {
                for (podcast in api.podcasts()) names[podcast.id] = podcast.title
            }
            for (item in details) {
                val state = remote[item.id] ?: EpisodeState(item.id, 0, "", null, Instant.DISTANT_PAST)
                added += Episode(
                    item.id, item.title, names.getValue(item.podcastId), item.enclosureUrl,
                    item.durationS?.times(1000), state, podcastId = item.podcastId,
                )
            }
        }
    }

    suspend fun freshState(id: Long) {
        val session = Store.library.value.session ?: return
        if (session.token == null) return
        try {
            val remote = withTimeoutOrNull(2_000) { Api(session).position(id) } ?: return
            Store.update { library ->
                if (library.session != session || Store.playing == id) return@update library
                val merged = library.change(id) { it.merge(remote) }
                if (remote.status.isNotEmpty()) Downloads.cleaned(merged) else merged
            }
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            // The local file must also play offline.
        }
    }
}

class SendWorker(context: Context, params: WorkerParameters) : CoroutineWorker(context, params) {
    override suspend fun doWork(): Result {
        Sync.send()
        val library = Store.library.value
        return if (library.signedIn && library.episodes.any { it.unsent }) Result.retry() else Result.success()
    }
}
