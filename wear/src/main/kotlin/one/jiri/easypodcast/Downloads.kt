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
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.guava.await
import kotlinx.coroutines.launch

private const val RESERVE = 256L * 1024 * 1024

object Downloads {
    val progress = MutableStateFlow<Int?>(null)

    /** Synchronises now and downloads on the charger, at once when the watch is already there. */
    fun start() {
        if (!Store.library.value.signedIn) return
        CoroutineScope(Dispatchers.IO).launch {
            val work = WorkManager.getInstance(Store.context)
            if (work.getWorkInfosForUniqueWork("downloads").await().none { it.state == WorkInfo.State.RUNNING }) {
                val job = PeriodicWorkRequestBuilder<DownloadWorker>(1, TimeUnit.HOURS)
                    .setConstraints(Constraints.Builder().setRequiresCharging(true).build())
                    .setBackoffCriteria(BackoffPolicy.LINEAR, 10, TimeUnit.MINUTES)
                    .build()
                work.enqueueUniquePeriodicWork("downloads", ExistingPeriodicWorkPolicy.CANCEL_AND_REENQUEUE, job)
            }
            Sync.sync()
        }
    }

    suspend fun run(): Waiting {
        val synced = Sync.sync()
        val library = Store.library.value
        if (!library.signedIn) return Waiting.CHARGER
        if (library.missing.isEmpty()) return if (synced) Waiting.CHARGER else Waiting.RETRY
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
        val manager = Store.context.getSystemService(ConnectivityManager::class.java)
        manager.requestNetwork(request, callback, 60_000)
        try {
            val network = wifi.await() ?: return Waiting.WIFI
            return if (synced || Sync.sync(network)) downloadMissing(network) else Waiting.RETRY
        } finally {
            manager.unregisterNetworkCallback(callback)
            cleanup()
        }
    }

    private suspend fun downloadMissing(network: Network): Waiting {
        val library = Store.library.value
        val api = Api(library.session!!, network)
        var waiting = Waiting.CHARGER
        for (id in library.missing) {
            try {
                download(api, id)
            } catch (e: CancellationException) {
                throw e
            } catch (_: NoSpace) {
                return Waiting.SPACE
            } catch (_: Exception) {
                // One broken episode must not hold up the others.
                waiting = Waiting.RETRY
            }
        }
        return waiting
    }

    suspend fun download(api: Api, id: Long) {
        val part = File(Store.directory, "$id.part")
        val validator = File(Store.directory, "$id.validator")
        Store.directory.mkdirs()
        progress.value = 0
        try {
            // Addresses in some feeds expire, so the saved details are not enough.
            var next: URL? = URL(api.episode(id).enclosureUrl)
            var requests = 0
            while (next != null) {
                check(++requests <= 10)
                next = http(api.network, next) { save(part, validator) }
            }
            Store.update { library ->
                if (library.session != api.session || id !in library.missing) return@update library
                val bytes = part.length()
                check(part.renameTo(Store.file(id)))
                validator.delete()
                library.change(id) { it.copy(bytes = bytes) }
            }
        } finally {
            progress.value = null
        }
    }

    /** Returns the address to ask next, or null when the file is complete. */
    private fun HttpURLConnection.save(part: File, validator: File): URL? {
        val saved = if (validator.exists()) validator.readText() else null
        val offset = if (saved == null) 0 else part.length()
        setRequestProperty("Accept-Encoding", "identity")
        if (offset > 0) {
            setRequestProperty("Range", "bytes=$offset-")
            setRequestProperty("If-Range", saved)
        }
        val code = responseCode
        if (code in listOf(301, 302, 303, 307, 308)) return URL(url, getHeaderField("Location"))
        val current = getHeaderField("ETag")?.takeIf { it.startsWith('"') } ?: getHeaderField("Last-Modified")
        if (code == 416 || code == 206 && current != null && current != saved) {
            validator.delete()
            return url
        }
        val type = contentType.orEmpty().lowercase()
        if (code != 200 && code != 206 || type.startsWith("text/") || type.startsWith("application/json")) {
            throw IOException("HTTP $code $type")
        }

        var size = if (code == 206) offset else 0
        val total = if (code == 206) {
            Regex("bytes $offset-\\d+/(\\d+)").matchEntire(getHeaderField("Content-Range").orEmpty())!!.groupValues[1].toLong()
        } else {
            contentLengthLong
        }
        reserve(total - size)
        if (size == 0L) {
            part.delete()
            validator.delete()
            if (current != null) validator.writeText(current)
        }
        FileOutputStream(part, true).use { output ->
            val buffer = ByteArray(64 * 1024)
            while (true) {
                val count = inputStream.read(buffer)
                if (count < 0) break
                reserve(count.toLong())
                output.write(buffer, 0, count)
                size += count
                if (total > 0) progress.value = (size * 100 / total).toInt()
            }
        }
        if (size == 0L || total >= 0 && size != total) throw IOException("$size of $total bytes")
        return null
    }

    private fun reserve(bytes: Long) {
        fun free() = StatFs(Store.directory.path).availableBytes - RESERVE
        if (free() >= bytes) return
        cleanup(lowSpace = true)
        if (free() < bytes) throw NoSpace()
    }

    fun cleanup(lowSpace: Boolean = false) = Store.update { cleaned(it, lowSpace) }

    /** Deletes the files nobody needs and forgets their episodes. */
    fun cleaned(library: Library, lowSpace: Boolean = false): Library {
        val wanted = library.wanted
        // An unwanted episode waits for its replacement, so there is always something to play.
        val onlyWanted = lowSpace || library.missing.isEmpty()
        val keep = wanted.flatMap { listOf("$it.part", "$it.validator") }.toMutableSet()
        val episodes = library.episodes.mapNotNull {
            val loaded = it.id == Store.loaded
            val useful = loaded || !it.finished && (it.id in wanted || !onlyWanted)
            when {
                useful && it.bytes != null -> it.also { keep += "${it.id}" }
                loaded || it.unsent || it.id in wanted -> it.copy(bytes = null)
                else -> null
            }
        }
        Store.directory.listFiles()?.filter { it.name !in keep }?.forEach(File::delete)
        val finished = library.episodes.filter { it.finished }.map { it.id }
        return library.copy(episodes = episodes, queue = library.queue - finished.toSet())
    }

    class NoSpace : IOException()
}

class DownloadWorker(context: Context, params: WorkerParameters) : CoroutineWorker(context, params) {
    override suspend fun doWork(): Result {
        // A run stopped by unplugging leaves this behind.
        Store.update { it.copy(waiting = Waiting.CHARGER) }
        val waiting = attempt { Downloads.run() } ?: Waiting.RETRY
        Store.update { it.copy(waiting = waiting) }
        return if (waiting == Waiting.RETRY) Result.retry() else Result.success()
    }
}
