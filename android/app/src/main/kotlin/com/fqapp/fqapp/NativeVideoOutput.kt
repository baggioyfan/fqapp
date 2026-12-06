package com.fqapp.fqapp

import android.view.Surface
import androidx.media3.common.Player
import io.flutter.view.TextureRegistry

/**
 * Owns the decoder and its Flutter-managed output surface on the platform thread.
 *
 * Two surface moves share this class and must not step on each other:
 *
 * - [swapped] — the software-decoder path from #2: decoder output moves once
 *   from the ImageReader producer to a legacy SurfaceTexture entry so the
 *   decoder's crop rect applies instead of drawing stride padding as a green
 *   bar.
 * - [floating] — the #24 background floating window: the decoder temporarily
 *   renders to the overlay's SurfaceView and comes back to whichever Flutter
 *   surface is current when playback returns.
 */
internal class NativeVideoOutput(
    private val player: Player,
    private val producer: TextureRegistry.SurfaceProducer
) : TextureRegistry.SurfaceProducer.Callback {
    private var released = false
    private var needsSurface = true
    private var surfaceTextureEntry: TextureRegistry.SurfaceTextureEntry? = null
    private var surfaceTextureSurface: Surface? = null
    private var swapped = false

    /**
     * 解码器当前绑定的那个 Surface（`setVideoSurface` 的实参）。
     *
     * 只用来回答一件事：清理时该不该 `clearVideoSurface()`。清理回调可能在
     * 解码器已经换到别的 Surface（悬浮窗、软解换 SurfaceTexture）之后才到，
     * 那时再清一次会把刚刚绑好的那一份打掉，界面就是黑的。
     */
    private var boundSurface: Surface? = null

    /** 最近一次从 producer 拿到的 Surface，用于和 [boundSurface] 比身份。 */
    private var producerSurface: Surface? = null

    /**
     * True while the decoder renders to the floating overlay instead of the
     * Flutter texture. While floating, producer callbacks must not clear the
     * overlay surface; they only record that the Flutter surface needs a
     * rebind when playback returns.
     */
    private var floating = false

    val textureId: Long
        get() = surfaceTextureEntry?.id() ?: producer.id()

    fun attach() {
        if (released || swapped) return
        producer.setCallback(this)
        onSurfaceAvailable()
    }

    override fun onSurfaceAvailable() {
        if (released || swapped) return
        if (floating) {
            needsSurface = false
            return
        }
        if (!needsSurface) return
        // A restored producer may return a different Surface. Never keep the
        // Surface returned before cleanup or bind it back to the decoder.
        val surface = producer.surface
        producerSurface = surface
        // 绑定失败（Surface 已经无效）时不能把 needsSurface 清掉，否则要等
        // 下一次回调才可能重绑 —— 而这时候画面是黑的。
        needsSurface = !bindPlayerSurface(surface)
    }

    override fun onSurfaceCleanup() {
        // Producer callbacks no longer own the replacement SurfaceTexture.
        if (released || swapped) return
        needsSurface = true
        // While floating the overlay owns the surface; only remember that the
        // Flutter side will need a rebind later.
        if (floating) {
            producerSurface = null
            return
        }
        // 只在解码器确实还绑在 producer 那个 Surface 上时才清：换到悬浮窗或
        // 软解 SurfaceTexture 之后清一次，等于把还在用的输出打掉。
        if (boundSurface != null && boundSurface === producerSurface) {
            player.clearVideoSurface()
            boundSurface = null
        }
        producerSurface = null
    }

    /** Detach the Flutter texture so the decoder can render to the floating overlay. */
    fun detachForFloating() {
        if (released) return
        floating = true
        player.clearVideoSurface()
        boundSurface = null
    }

    /** Bind the decoder to the floating overlay's surface. */
    fun attachFloating(surface: Surface) {
        if (released) return
        bindPlayerSurface(surface)
    }

    /**
     * Return the decoder to the Flutter texture. If the Flutter surface was
     * cleaned up while floating, [needsSurface] stays true and the next
     * [onSurfaceAvailable] rebinds it; otherwise rebind immediately.
     */
    fun restoreFromFloating() {
        if (released) return
        floating = false
        player.clearVideoSurface()
        boundSurface = null
        // After a #2 swap the current Flutter surface is the SurfaceTexture
        // entry, not the producer.
        if (needsSurface) return
        if (swapped) {
            surfaceTextureSurface?.let { bindPlayerSurface(it) }
        } else {
            bindPlayerSurface(producer.surface)
        }
    }

    /**
     * Moves decoder output from the ImageReader producer to a legacy
     * SurfaceTexture entry. Only the SurfaceTexture path applies the decoder
     * crop rect: the ImageReader producer draws the whole allocation,
     * including stride padding, as a green bar on software decoders (#2).
     * Returns the new texture id, or null when already swapped. The caller
     * must forward the id to Dart so it rebuilds its Texture widget.
     * The old producer is released only after the player has moved to the
     * new surface, so the decoder never writes to a released surface. When
     * creation of the new surface fails, the old output stays untouched.
     */
    fun swapToSurfaceTexture(
        textureRegistry: TextureRegistry
    ): Long? {
        if (released || swapped) return null
        val entry = textureRegistry.createSurfaceTexture()
        val surface = Surface(entry.surfaceTexture())
        try {
            if (!floating) player.setVideoSurface(surface)
            if (!floating) boundSurface = surface
        } catch (error: Throwable) {
            try {
                surface.release()
            } catch (_: Throwable) {
            }
            try {
                entry.release()
            } catch (_: Throwable) {
            }
            throw error
        }
        // Publish the replacement before releasing the old producer: cleanup
        // may run synchronously even if removing its callback fails.
        surfaceTextureEntry = entry
        surfaceTextureSurface = surface
        swapped = true
        needsSurface = false
        try {
            producer.setCallback(null)
        } catch (_: Throwable) {
        }
        try {
            producer.release()
        } catch (_: Throwable) {
        }
        return entry.id()
    }

    /**
     * 把解码器绑到 [surface]，并记下它作为当前绑定的那一份。
     *
     * 返回 false 表示这次没绑上：Surface 已经失效（生产端在被回收后会短暂返回
     * 无效 Surface）。调用方必须保留「还需要一个 Surface」的状态，等下一次
     * 回调重试 —— 同化上游 #591 里 `bindPlayerSurface` 的前半段。
     *
     * setVideoSurface 自己抛的异常**不吞**：创建阶段绑不上必须让 handleCreate
     * 看到并回收资源（见 NativeVideoOutputTest 的 failedInitialBinding 用例）。
     */
    private fun bindPlayerSurface(surface: Surface): Boolean {
        if (!surface.isValid) return false
        player.setVideoSurface(surface)
        boundSurface = surface
        return true
    }

    fun rotationCorrection(formatRotationDegrees: Int): Int =
        if (swapped) 0
        else if (!producer.handlesCropAndRotation() &&
            formatRotationDegrees in listOf(90, 180, 270)
        ) formatRotationDegrees else 0

    /** 诊断用：producer 是否已代劳裁剪与旋转（决定上面那条分支）。 */
    fun handlesCropAndRotation(): Boolean =
        swapped || producer.handlesCropAndRotation()

    fun release() {
        if (released) return
        released = true
        try {
            if (!swapped) producer.setCallback(null)
        } finally {
            // The decoder must stop writing before Flutter releases the
            // surface. The producer owns Surface.release(), including cleanup.
            try {
                player.release()
            } finally {
                if (swapped) {
                    try {
                        surfaceTextureSurface?.release()
                    } finally {
                        surfaceTextureEntry?.release()
                    }
                } else {
                    producer.release()
                }
            }
        }
    }
}
