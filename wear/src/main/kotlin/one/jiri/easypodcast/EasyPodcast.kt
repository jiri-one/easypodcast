package one.jiri.easypodcast

import android.app.Application
import androidx.wear.tiles.TileService
import kotlinx.coroutines.MainScope
import kotlinx.coroutines.flow.distinctUntilChangedBy
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.launch
import one.jiri.easypodcast.ui.note
import one.jiri.easypodcast.ui.remaining

class EasyPodcast : Application() {
    override fun onCreate() {
        super.onCreate()
        Store.open(this)
        MainScope().launch {
            Store.library
                .distinctUntilChangedBy { library ->
                    val episode = library.playable.firstOrNull()
                    // What is left of the playing episode would refresh the tile every minute.
                    val left = episode?.takeIf { it.id != Store.playing }?.let(::remaining)
                    Triple(episode?.id, left, note(library))
                }
                .drop(1)
                .collect { TileService.getUpdater(this@EasyPodcast).requestUpdate(ContinueTile::class.java) }
        }
    }
}
