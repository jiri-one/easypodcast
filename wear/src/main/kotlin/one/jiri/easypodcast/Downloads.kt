package one.jiri.easypodcast

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.BatteryManager
import android.os.StatFs
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.Operation
import androidx.work.OutOfQuotaPolicy
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.coroutines.CoroutineContext
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

private const val RESERVE = 256L * 1024 * 1024
private const val REFRESH = "refresh"
private const val WRIST = "wrist"

object Downloads {
    val progress = MutableStateFlow<Int?>(null)
    private val lock = Mutex()
    private val charging get() = Store.context.getSystemService(BatteryManager::class.java).isCharging

    // A job left by a previous process still needs its first pull.
    private val refresh = AtomicBoolean(true)

    fun schedule(): Operation {
        val work = WorkManager.getInstance(Store.context)
        val charger = PeriodicWorkRequestBuilder<DownloadWorker>(15, TimeUnit.MINUTES)
            .setConstraints(Constraints(requiresCharging = true))
            .build()
        val wrist = PeriodicWorkRequestBuilder<DownloadWorker>(30, TimeUnit.MINUTES)
            .setConstraints(Constraints(NetworkType.UNMETERED, requiresBatteryNotLow = true))
            .addTag(WRIST)
            .build()
        // UPDATE also shortens the old hourly job without interrupting it.
        work.enqueueUniquePeriodicWork("downloads", ExistingPeriodicWorkPolicy.UPDATE, charger)
        return work.enqueueUniquePeriodicWork(WRIST, ExistingPeriodicWorkPolicy.UPDATE, wrist)
    }

    fun start() {
        if (!Store.library.value.signedIn) return
        // The job can wait for an unmetered network for hours.
        CoroutineScope(Dispatchers.IO).launch { Sync.sync() }
        val job = OneTimeWorkRequestBuilder<DownloadWorker>().addTag(REFRESH)
        val onCharger = charging
        if (onCharger) {
            job.setConstraints(Constraints(requiresCharging = true))
        } else {
            job.setConstraints(Constraints(NetworkType.UNMETERED))
                .setExpedited(OutOfQuotaPolicy.RUN_AS_NON_EXPEDITED_WORK_REQUEST)
        }
        val name = if (onCharger) "refreshOnCharger" else REFRESH
        // KEEP alone can lose a message just as the running worker returns.
        val policy = if (refresh.getAndSet(true)) ExistingWorkPolicy.KEEP else ExistingWorkPolicy.APPEND_OR_REPLACE
        WorkManager.getInstance(Store.context).enqueueUniqueWork(name, policy, job.build())
    }

    suspend fun run(tags: Set<String> = emptySet()): Waiting = lock.withLock {
        val onCharger = charging
        if (WRIST in tags && onCharger) return Waiting.CHARGER
        if (!refresh.getAndSet(false) && REFRESH in tags) return Waiting.CHARGER
        Store.update { it.copy(waiting = Waiting.CHARGER) }
        try {
            val waiting = attempt { syncAndDownload() } ?: Waiting.RETRY
            if (waiting == Waiting.RETRY) refresh.set(true)
            Store.update { it.copy(waiting = waiting) }
            waiting
        } catch (e: CancellationException) {
            val library = Store.library.value
            if (onCharger && !charging && (refresh.get() || library.missing.any { it in library.picked })) start()
            refresh.set(true)
            throw e
        }
    }

    private suspend fun syncAndDownload(): Waiting {
        val synced = Sync.sync()
        val library = Store.library.value
        if (!library.signedIn) return Waiting.CHARGER
        val onCharger = charging
        if (library.missing.none { onCharger || it in library.picked }) {
            return if (synced) Waiting.CHARGER else Waiting.RETRY
        }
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
        manager.requestNetwork(request, callback, if (onCharger) 60_000 else 20_000)
        try {
            val network = wifi.await() ?: return Waiting.WIFI
            if (!synced && !Sync.sync(network)) return Waiting.RETRY
            var waiting = downloadMissing(network)
            while (refresh.getAndSet(false)) {
                if (!Sync.sync(network)) return Waiting.RETRY
                waiting = downloadMissing(network)
            }
            return waiting
        } finally {
            manager.unregisterNetworkCallback(callback)
        }
    }

    private suspend fun downloadMissing(network: Network): Waiting {
        val library = Store.library.value
        val api = Api(library.session!!, network)
        var waiting = Waiting.CHARGER
        for (id in library.missing) {
            if (refresh.get() || Store.library.value.session != api.session) break
            if (id !in library.picked && !charging) continue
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
            // The library does not keep the address, because some feeds change it all the time.
            var next: URL? = URL(api.episode(id).enclosureUrl)
            var requests = 0
            val context = currentCoroutineContext()
            while (next != null) {
                check(++requests <= 10)
                next = http(api.network, next) { save(part, validator, context) }
            }
            Sync.downloaded(api) { library ->
                if (id !in library.missing) return@downloaded library
                val bytes = part.length()
                check(part.renameTo(Store.file(id)))
                library.change(id) { it.copy(bytes = bytes) }.cleaned()
            }
        } finally {
            progress.value = null
        }
    }

    private fun HttpURLConnection.save(part: File, validator: File, context: CoroutineContext): URL? {
        val saved = if (validator.exists()) validator.readText() else null
        val offset = if (saved == null) 0 else part.length()
        setRequestProperty("Accept-Encoding", "identity")
        if (offset > 0) {
            setRequestProperty("Range", "bytes=$offset-")
            setRequestProperty("If-Range", saved)
        }
        val code = responseCode
        context.ensureActive()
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
                context.ensureActive()
                if (count < 0) break
                size += count
                if (total > 0) progress.value = (size * 100 / total).toInt()
                reserve(count.toLong())
                output.write(buffer, 0, count)
            }
        }
        if (size == 0L || total >= 0 && size != total) throw IOException("$size of $total bytes")
        return null
    }

    private fun reserve(bytes: Long) {
        fun free() = StatFs(Store.directory.path).availableBytes - RESERVE
        if (free() >= bytes) return
        Store.update { it.cleaned(lowSpace = true) }
        if (free() < bytes) throw NoSpace()
    }

    class NoSpace : IOException()
}

class WatchUpdate : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (!Store.library.value.signedIn) return
        val pending = goAsync()
        Downloads.schedule().result.addListener({ pending.finish() }, context.mainExecutor)
    }
}

class DownloadWorker(context: Context, params: WorkerParameters) : CoroutineWorker(context, params) {
    override suspend fun doWork(): Result {
        val waiting = Downloads.run(tags)
        // With every further retry the delay doubles, and it would soon exceed the period.
        return if (waiting == Waiting.RETRY && runAttemptCount == 0) Result.retry() else Result.success()
    }
}
