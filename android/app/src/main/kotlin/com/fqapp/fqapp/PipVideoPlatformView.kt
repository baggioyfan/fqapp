package com.fqapp.fqapp

import android.content.Context
import android.view.Surface
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import io.flutter.plugin.platform.PlatformView

/** PlatformView host for the full-page Android player output used by system PiP. */
internal class PipVideoPlatformView(
    context: Context,
    private val playerId: Int,
    private val attachSurface: (Int, Surface) -> Long,
    private val detachSurface: (Int, Surface, Long, String) -> Unit,
) : PlatformView {
    private val surfaceView = SurfaceView(context)
    private var surface: Surface? = null
    private var surfaceGeneration = -1L

    private val callback = object : SurfaceHolder.Callback {
        override fun surfaceCreated(holder: SurfaceHolder) {
            val current = holder.surface
            surface = current
            surfaceGeneration = attachSurface(playerId, current)
        }

        override fun surfaceChanged(
            holder: SurfaceHolder,
            format: Int,
            width: Int,
            height: Int,
        ) = Unit

        override fun surfaceDestroyed(holder: SurfaceHolder) {
            detachSurface("surface_destroyed")
        }
    }

    init {
        surfaceView.holder.addCallback(callback)
    }

    override fun getView(): View = surfaceView

    override fun dispose() {
        surfaceView.holder.removeCallback(callback)
        detachSurface("platform_view_dispose")
    }

    private fun detachSurface(reason: String) {
        // This call must finish the renderer handoff before the holder can
        // destroy its Surface. Never defer it to another main-looper turn.
        surface?.let { detachSurface(playerId, it, surfaceGeneration, reason) }
        surface = null
        surfaceGeneration = -1L
    }
}
