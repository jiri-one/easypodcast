package one.jiri.easypodcast

import com.google.android.gms.tasks.Task
import com.google.android.gms.tasks.Tasks
import com.google.android.gms.wearable.MessageEvent
import com.google.android.gms.wearable.WearableListenerService
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch

class PhoneListener : WearableListenerService() {
    override fun onMessageReceived(event: MessageEvent) {
        if (event.path == "/refresh") Downloads.start()
    }

    override fun onRequest(sourceNodeId: String, path: String, data: ByteArray): Task<ByteArray> {
        val answer = if (path == "/session" && signIn(data)) "ok" else ""
        return Tasks.forResult(answer.encodeToByteArray())
    }
}

fun signIn(data: ByteArray): Boolean {
    val session = attempt { json.decodeFromString<Session>(data.decodeToString()) }
    if (session?.token == null) return false
    val old = Store.library.value.session
    Store.update {
        if (it.session?.serverId == session.serverId) it.copy(session = session, reported = null)
        else Library(session)
    }
    Downloads.schedule()
    Downloads.start()
    if (old?.token != null && old.token != session.token) {
        CoroutineScope(Dispatchers.IO).launch { attempt { Api(old).logout() } }
    }
    return true
}
