package one.jiri.easypodcast

import kotlinx.coroutines.flow.MutableStateFlow

object Downloads {
    /** Percent of the episode being downloaded, null while nothing downloads. */
    val progress = MutableStateFlow<Int?>(null)
}
