package one.jiri.easypodcast

import android.app.Application
import androidx.wear.tiles.TileService
import kotlinx.coroutines.MainScope
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import one.jiri.easypodcast.ui.note
import one.jiri.easypodcast.ui.remaining

class EasyPodcast : Application() {
    override fun onCreate() {
        super.onCreate()
        Store.open(this)
        MainScope().launch {
            Store.library
                .map { library ->
                    val episode = library.playable.firstOrNull()
                    Triple(episode?.id, episode?.let(::remaining), note(library, downloading = null))
                }
                .distinctUntilChanged()
                .drop(1)
                .collect { TileService.getUpdater(this@EasyPodcast).requestUpdate(ContinueTile::class.java) }
        }
    }
}
