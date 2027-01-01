package one.jiri.easypodcast

import kotlin.time.Duration.Companion.minutes
import kotlin.time.Instant

const val MINUTE = 60_000L

fun episode(
    id: Long,
    title: String = "Díl $id",
    podcast: String = "Ukázkový pořad",
    positionMs: Long = 0,
    status: String = "",
    minutes: Long? = 45,
    minute: Int = 0,
    bytes: Long? = 48_300_000,
) =
    Episode(
        id,
        title,
        podcast,
        feedDurationMs = minutes?.let { it * MINUTE },
        EpisodeState(id, positionMs, status, durationMs = null, at(minute)),
        bytes = bytes,
    )

// Later than any real clock, which the app compares these times with.
fun at(minute: Int) = Instant.parse("2100-01-01T10:00:00Z") + minute.minutes

val signedIn = Library(Session("http://127.0.0.1:9", "token", "server"), etag = "1")
