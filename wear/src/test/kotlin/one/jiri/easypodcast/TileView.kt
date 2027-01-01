package one.jiri.easypodcast

import android.content.Context
import android.os.Looper
import android.widget.FrameLayout
import androidx.wear.protolayout.DeviceParametersBuilders.DeviceParameters
import androidx.wear.protolayout.DeviceParametersBuilders.SCREEN_SHAPE_ROUND
import androidx.wear.protolayout.LayoutElementBuilders.Layout
import androidx.wear.protolayout.ProtoLayoutScope
import androidx.wear.protolayout.material3.materialScopeWithResources
import androidx.wear.tiles.renderer.TileRenderer
import org.robolectric.Shadows.shadowOf

fun tileView(context: Context, library: Library, size: Int, fontScale: Float): FrameLayout {
    val device =
        DeviceParameters.Builder()
            .setScreenWidthDp(size)
            .setScreenHeightDp(size)
            .setScreenDensity(2f)
            .setScreenShape(SCREEN_SHAPE_ROUND)
            .setFontScale(fontScale)
            .build()
    val scope = ProtoLayoutScope()
    val layout =
        materialScopeWithResources(context, scope, device, allowDynamicTheme = false, TileColors) { tileLayout(library) }
    return FrameLayout(context).also {
        TileRenderer(context, Runnable::run) {}
            .inflateAsync(Layout.fromLayoutElement(layout), scope.collectResources(), it)
        shadowOf(Looper.getMainLooper()).idle()
    }
}
