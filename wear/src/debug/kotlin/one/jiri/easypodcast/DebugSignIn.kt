package one.jiri.easypodcast

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import java.io.File

class DebugSignIn : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val file = File(context.filesDir, "session.json")
        if (!file.isFile) return
        try {
            signIn(file.readBytes())
        } finally {
            file.delete()
        }
    }
}
