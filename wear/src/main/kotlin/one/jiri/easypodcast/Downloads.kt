package one.jiri.easypodcast

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.StatFs
import androidx.work.BackoffPolicy
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkInfo
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.guava.await
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull

object Downloads {
    val progress = MutableStateFlow<Int?>(null)

    fun onOpen(context: Context) {
        start(context)
        CoroutineScope(Dispatchers.IO).launch { Sync.sync() }
    }

    fun start(context: Context) {
        if (!Store.library.value.signedIn) return
        val work = WorkManager.getInstance(context)
        CoroutineScope(Dispatchers.IO).launch {
            val scheduled = work.getWorkInfosForUniqueWork("downloads").await()
            if (scheduled.any { it.state == WorkInfo.State.RUNNING }) return@launch
            val job = PeriodicWorkRequestBuilder<DownloadWorker>(1, TimeUnit.HOURS)
                .setConstraints(Constraints.Builder().setRequiresCharging(true).build())
                .setBackoffCriteria(BackoffPolicy.LINEAR, 10, TimeUnit.MINUTES)
                .build()
            work.enqueueUniquePeriodicWork("downloads", ExistingPeriodicWorkPolicy.CANCEL_AND_REENQUEUE, job)
        }
    }

    suspend fun run(): Waiting {
        if (!Store.library.value.signedIn) return Waiting.CHARGER
        val synced = Sync.sync()
        cleanup()
        val library = Store.library.value
        if (!library.signedIn) return Waiting.CHARGER
        if (library.missing.isEmpty()) return if (synced) Waiting.CHARGER else Waiting.RETRY
        val manager = Store.context.getSystemService(ConnectivityManager::class.java)
        val wifi = CompletableDeferred<Network?>()
        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                wifi.complete(network)
            }

            override fun onUnavailable() {
                wifi.complete(null)
            }
        }
        val request = NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
            .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
            .build()
        manager.requestNetwork(request, callback, 60_000)
        try {
            val network = withTimeoutOrNull(60_000) { wifi.await() } ?: return Waiting.WIFI
            if (!synced && !Sync.sync(network)) return Waiting.RETRY
            val current = Store.library.value
            val api = Api(current.session ?: return Waiting.CHARGER, network)
            var waiting = Waiting.CHARGER
            for (id in current.missing) {
                if (Store.library.value.session != api.session) return Waiting.RETRY
                if (id !in Store.library.value.missing) continue
                try {
                    download(api, id)
                } catch (e: CancellationException) {
                    throw e
                } catch (_: NoSpace) {
                    return Waiting.SPACE
                } catch (_: Exception) {
                    waiting = Waiting.RETRY
                }
            }
            return waiting
        } finally {
            manager.unregisterNetworkCallback(callback)
            cleanup()
        }
    }

    fun cleanup(lowSpace: Boolean = false) = Store.update { cleaned(it, lowSpace) }

    fun cleaned(library: Library, lowSpace: Boolean = false): Library {
        val wanted = library.wanted
        val deleteOld = lowSpace || library.missing.isEmpty()
        val keep = mutableSetOf<String>()
        val episodes = library.episodes.mapNotNull { episode ->
            val id = episode.id
            val loaded = id == Store.loaded
            val save = loaded || (!episode.finished && (id in wanted || !deleteOld))
            if (save && episode.bytes != null) {
                keep.add("$id")
                return@mapNotNull episode
            }
            if (id in wanted && (progress.value != null || File(Store.directory, "$id.validator").isFile)) {
                keep.add("$id.part")
                keep.add("$id.validator")
            }
            if (loaded || episode.unsent || id in wanted) episode.copy(bytes = null) else null
        }
        Store.directory.listFiles()?.filter { it.name !in keep }?.forEach { it.delete() }
        val finished = library.episodes.filter { it.finished }.map { it.id }.toSet()
        return library.copy(episodes = episodes, queue = library.queue - finished)
    }

    private fun reserve(bytes: Long) {
        val disk = StatFs(Store.directory.path)
        if (disk.availableBytes - RESERVE >= bytes) return
        cleanup(lowSpace = true)
        disk.restat(Store.directory.path)
        if (disk.availableBytes - RESERVE < bytes) throw NoSpace()
    }

    suspend fun download(api: Api, id: Long) {
        val details = api.episode(id)
        val part = File(Store.directory, "$id.part")
        val validator = File(Store.directory, "$id.validator")
        Store.directory.mkdirs()
        reserve(1)
        var url = URL(details.enclosureUrl)
        var offset = part.length()
        val previous = if (validator.exists()) validator.readText() else null
        if (previous.isNullOrBlank()) offset = 0
        var redirects = 0
        val context = currentCoroutineContext()
        try {
            progress.value = 0
            while (true) {
                check(api.session == Store.library.value.session)
                require(url.protocol == "https" || url.protocol == "http")
                val next = http(api.network, url) {
                    setRequestProperty("Accept-Encoding", "identity")
                    if (offset > 0) {
                        setRequestProperty("Range", "bytes=$offset-")
                        setRequestProperty("If-Range", previous)
                    }
                    when (responseCode) {
                        301, 302, 303, 307, 308 -> {
                            require(++redirects <= 10)
                            URL(url, requireNotNull(getHeaderField("Location")))
                        }
                        416 -> {
                            require(offset > 0)
                            offset = 0
                            url
                        }
                        200, 206 -> {
                            val tag = getHeaderField("ETag")?.takeIf { it.startsWith('"') && it.endsWith('"') }
                                ?: getHeaderField("Last-Modified")
                            if (responseCode == 206 && tag != null && previous != tag) {
                                require(offset > 0)
                                offset = 0
                                return@http url
                            }
                            if (responseCode == 200) offset = 0
                            copyBody(part, validator, tag, offset) {
                                context.ensureActive()
                                check(Store.library.value.session == api.session)
                            }
                            null
                        }
                        else -> throw IOException()
                    }
                } ?: break
                url = next
            }
            Store.update { library ->
                check(library.session == api.session)
                if (id !in library.missing) return@update library
                val size = part.length()
                check(size > 0 && part.renameTo(Store.file(id)))
                validator.delete()
                library.change(id) { it.copy(url = details.enclosureUrl, bytes = size) }
            }
        } finally {
            progress.value = null
        }
    }

    private fun HttpURLConnection.rangeSize(offset: Long): Long {
        require(offset > 0)
        val range = requireNotNull(CONTENT_RANGE.matchEntire(getHeaderField("Content-Range").orEmpty()))
        val (start, end, size) = range.destructured
        require(start.toLong() == offset && end.toLong() == size.toLong() - 1)
        require(contentLengthLong == -1L || contentLengthLong == size.toLong() - offset)
        return size.toLong()
    }

    private fun HttpURLConnection.copyBody(
        part: File,
        validator: File,
        tag: String?,
        offset: Long,
        checkActive: () -> Unit,
    ) {
        val type = contentType.orEmpty().substringBefore(';').trim().lowercase()
        require(!type.startsWith("text/") && type != "application/json")
        require(contentEncoding == null || contentEncoding.equals("identity", true))
        val total = if (responseCode == 206) rangeSize(offset) else contentLengthLong
        var size = offset
        val stream = synchronized(Store) {
            checkActive()
            if (offset == 0L) {
                part.delete()
                validator.delete()
            } else check(part.length() == offset)
            if (total >= 0) reserve(total - offset)
            if (offset == 0L && tag != null) validator.writeText(tag)
            FileOutputStream(part, offset > 0)
        }
        stream.use { output ->
            inputStream.use { input ->
                val buffer = ByteArray(64 * 1024)
                while (true) {
                    val count = input.read(buffer)
                    if (count < 0) break
                    checkActive()
                    reserve(count.toLong())
                    output.write(buffer, 0, count)
                    size += count
                    if (total > 0) progress.value = (size * 100 / total).toInt().coerceAtMost(100)
                }
            }
        }
        check(size > offset && (total < 0 || size == total))
    }

    private const val RESERVE = 256L * 1024 * 1024
    private val CONTENT_RANGE = Regex("bytes ([0-9]+)-([0-9]+)/([0-9]+)")
    class NoSpace : IOException()
}

class DownloadWorker(context: Context, params: WorkerParameters) : CoroutineWorker(context, params) {
    override suspend fun doWork(): Result {
        Store.update { it.copy(waiting = Waiting.CHARGER) }
        val waiting = try {
            Downloads.run()
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            Waiting.RETRY
        }
        currentCoroutineContext().ensureActive()
        Store.update { it.copy(waiting = waiting) }
        return if (waiting == Waiting.RETRY) Result.retry() else Result.success()
    }
}
