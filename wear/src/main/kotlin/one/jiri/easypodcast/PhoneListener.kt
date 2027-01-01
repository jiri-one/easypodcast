package one.jiri.easypodcast

import com.google.android.gms.tasks.Task
import com.google.android.gms.tasks.Tasks
import com.google.android.gms.wearable.WearableListenerService
import java.net.URI
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch

class PhoneListener : WearableListenerService() {
    override fun onRequest(sourceNodeId: String, path: String, data: ByteArray): Task<ByteArray> {
        val ok = path == "/session" && signIn(data)
        return Tasks.forResult(if (ok) "ok".encodeToByteArray() else byteArrayOf())
    }
}

fun signIn(data: ByteArray): Boolean {
    val session = try {
        val value = json.decodeFromString<Session>(data.decodeToString(throwOnInvalidSequence = true))
        val origin = URI(value.serverUrl)
        require(origin.scheme in listOf("https", "http") && !origin.host.isNullOrBlank())
        require(origin.port == -1 || origin.port in 1..65535)
        require(origin.userInfo == null && origin.path.isEmpty() && origin.query == null && origin.fragment == null)
        require(!value.token.isNullOrEmpty() && value.token.all { it in '!'..'~' })
        require(value.serverId.isNotBlank() && value.serverId.none { it.isWhitespace() || it.isISOControl() })
        value
    } catch (_: Exception) {
        return false
    }

    var previous: Session? = null
    Store.update(commit = true) { library ->
        previous = library.session
        if (library.session?.serverId == session.serverId) library.copy(session = session)
        else Library(session = session)
    }
    Downloads.start(Store.context)
    if (Store.library.value.episodes.any { it.unsent }) Sync.report()
    val old = previous
    if (old?.token != null && old.token != session.token) {
        CoroutineScope(Dispatchers.IO).launch {
            try {
                Api(old).logout()
            } catch (_: Exception) {
                // A failed logout cannot undo the new sign-in.
            }
        }
    }
    return true
}
