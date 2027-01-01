package one.jiri.easypodcast

import kotlin.time.Instant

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
        "https://example.com/$id.mp3",
        feedDurationMs = minutes?.let { it * 60_000 },
        EpisodeState(id, positionMs, status, durationMs = null, at(minute)),
        bytes = bytes,
    )

fun at(minute: Int) = Instant.parse("2027-01-01T10:00:00Z") + kotlin.time.Duration.parse("${minute}m")

val signedIn = Library(Session("http://127.0.0.1:18080", "token", "server"), etag = "1")
