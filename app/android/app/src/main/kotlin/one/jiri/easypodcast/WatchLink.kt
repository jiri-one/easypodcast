package one.jiri.easypodcast

import android.content.Context
import com.google.android.gms.wearable.CapabilityClient
import com.google.android.gms.wearable.Wearable
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

internal class WatchLink(private val context: Context) : MethodChannel.MethodCallHandler {
    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "hasWatch" -> findWatch(CapabilityClient.FILTER_ALL, result)
                "reachableWatch" -> findWatch(CapabilityClient.FILTER_REACHABLE, result)
                "sendSession" -> {
                    val id = requireNotNull(call.argument<String>("id"))
                    val session = requireNotNull(call.argument<ByteArray>("session"))
                    Wearable.getMessageClient(context).sendRequest(id, "/session", session)
                        .addOnCompleteListener { task ->
                            result.success(task.isSuccessful && task.result?.decodeToString() == "ok")
                        }
                }
                else -> result.notImplemented()
            }
        } catch (_: RuntimeException) {
            result.error("unavailable", "Watch unavailable", null)
        }
    }

    private fun findWatch(filter: Int, result: MethodChannel.Result) {
        Wearable.getCapabilityClient(context).getCapability("easypodcast_watch", filter)
            .addOnCompleteListener { task ->
                if (!task.isSuccessful) {
                    result.error("unavailable", "Watch discovery failed", null)
                    return@addOnCompleteListener
                }
                val nodes = task.result.nodes
                if (filter == CapabilityClient.FILTER_ALL) {
                    result.success(nodes.isNotEmpty())
                } else {
                    val node = nodes.firstOrNull { it.isNearby } ?: nodes.firstOrNull()
                    result.success(node?.let { mapOf("id" to it.id, "name" to it.displayName) })
                }
            }
    }
}
