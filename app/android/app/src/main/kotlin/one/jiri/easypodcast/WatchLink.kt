package one.jiri.easypodcast

import android.content.Context
import com.google.android.gms.wearable.CapabilityClient
import com.google.android.gms.wearable.Wearable
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

internal class WatchLink(private val context: Context) : MethodChannel.MethodCallHandler {
    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "pairedWatch" -> findWatch(CapabilityClient.FILTER_ALL, result)
            "reachableWatch" -> findWatch(CapabilityClient.FILTER_REACHABLE, result)
            "refreshWatch" -> {
                result.success(null)
                refreshWatch()
            }
            "sendSession" ->
                Wearable.getMessageClient(context)
                    .sendRequest(call.argument<String>("id")!!, "/session", call.argument<ByteArray>("session")!!)
                    .addOnCompleteListener { result.success(it.isSuccessful && it.result?.decodeToString() == "ok") }
            else -> result.notImplemented()
        }
    }

    private fun watches(filter: Int) =
        Wearable.getCapabilityClient(context).getCapability("easypodcast_watch", filter)

    private fun refreshWatch() {
        runCatching {
            watches(CapabilityClient.FILTER_REACHABLE).addOnSuccessListener { capability ->
                for (node in capability.nodes) {
                    runCatching {
                        Wearable.getMessageClient(context).sendMessage(node.id, "/refresh", byteArrayOf())
                    }
                }
            }
        }
    }

    private fun findWatch(filter: Int, result: MethodChannel.Result) {
        watches(filter)
            .addOnSuccessListener { capability ->
                val watch = capability.nodes.maxByOrNull { it.isNearby }
                result.success(watch?.let { mapOf("id" to it.id, "name" to it.displayName) })
            }
            .addOnFailureListener { result.error("unavailable", it.message, null) }
    }
}
