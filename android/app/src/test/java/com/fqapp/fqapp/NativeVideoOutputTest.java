package com.fqapp.fqapp;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertThrows;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.Mockito.clearInvocations;
import static org.mockito.Mockito.doThrow;
import static org.mockito.Mockito.inOrder;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.never;
import static org.mockito.Mockito.verify;
import static org.mockito.Mockito.verifyNoInteractions;
import static org.mockito.Mockito.verifyNoMoreInteractions;
import static org.mockito.Mockito.when;

import android.view.Surface;
import androidx.media3.common.Player;
import io.flutter.view.TextureRegistry;
import org.junit.Before;
import org.junit.Test;
import org.mockito.InOrder;

public class NativeVideoOutputTest {
    private Player player;
    private TextureRegistry.SurfaceProducer producer;
    private NativeVideoOutput output;
    private Surface firstSurface;
    private Surface restoredSurface;

    @Before
    public void setUp() {
        player = mock(Player.class);
        producer = mock(TextureRegistry.SurfaceProducer.class);
        firstSurface = mock(Surface.class);
        restoredSurface = mock(Surface.class);
        when(producer.getSurface()).thenReturn(firstSurface, restoredSurface);
        when(producer.id()).thenReturn(23L);
        // Mockito 的默认值是 false，而真实 Surface 在有效期内是 true。
        when(firstSurface.isValid()).thenReturn(true);
        when(restoredSurface.isValid()).thenReturn(true);
        output = new NativeVideoOutput(player, producer);
    }

    @Test
    public void duplicateAvailabilityKeepsTheExistingDecoderSurface() {
        output.attach();
        verify(producer).setCallback(output);
        verify(player).setVideoSurface(firstSurface);
        assertEquals(23L, output.getTextureId());
        clearInvocations(player, producer);

        output.onSurfaceAvailable();
        output.onSurfaceAvailable();
        verifyNoInteractions(player, producer);
    }

    @Test
    public void cleanupAndRestoreBindTheNewSurfaceWithoutRestartingPlayback() {
        output.attach();
        clearInvocations(player, producer);

        output.onSurfaceCleanup();
        output.onSurfaceCleanup();
        output.onSurfaceAvailable();
        output.onSurfaceAvailable();

        InOrder order = inOrder(player, producer);
        order.verify(player).clearVideoSurface();
        order.verify(producer).getSurface();
        order.verify(player).setVideoSurface(restoredSurface);
        verifyNoMoreInteractions(player, producer);
        // Surface 的 release 归 Flutter 所有；这里只能读 isValid()，不该碰它。
        verify(firstSurface, never()).release();
        verify(restoredSurface, never()).release();
    }

    @Test
    public void releaseStopsTheDecoderBeforeTheSurfaceAndIgnoresLateCallbacks() {
        output.attach();
        clearInvocations(player, producer);

        output.release();
        output.release();
        output.onSurfaceAvailable();
        output.onSurfaceCleanup();
        output.attach();

        InOrder order = inOrder(player, producer);
        order.verify(producer).setCallback(null);
        order.verify(player).release();
        order.verify(producer).release();
        verifyNoMoreInteractions(player, producer);
        // Surface 的 release 归 Flutter 所有；这里只能读 isValid()，不该碰它。
        verify(firstSurface, never()).release();
        verify(restoredSurface, never()).release();
    }

    @Test
    public void decoderReleaseFailureStillReleasesTheProducer() {
        output.attach();
        clearInvocations(player, producer);
        doThrow(new IllegalStateException("release failed")).when(player).release();

        assertThrows(IllegalStateException.class, output::release);
        output.release();
        output.onSurfaceAvailable();
        output.onSurfaceCleanup();

        verify(producer).setCallback(null);
        verify(player).release();
        verify(producer).release();
        verifyNoMoreInteractions(player, producer);
    }

    @Test
    public void failedInitialBindingCanReleaseBothAllocatedResources() {
        doThrow(new IllegalStateException("bind failed"))
                .when(player).setVideoSurface(firstSurface);
        assertThrows(IllegalStateException.class, output::attach);

        output.release();
        verify(player).release();
        verify(producer).release();
        verify(firstSurface, never()).release();
    }

    /**
     * 生产端在被回收后可能短暂返回一个已经失效的 Surface。绑它既不会出画，
     * 还会把「需要一个 Surface」的状态清掉 —— 必须保留待重绑，等下一次回调。
     */
    @Test
    public void invalidSurfaceKeepsTheRebindPending() {
        when(firstSurface.isValid()).thenReturn(false);
        output.attach();
        verify(player, never()).setVideoSurface(any(Surface.class));

        // 下一次回调拿到有效 Surface 才真正绑上。
        output.onSurfaceAvailable();
        verify(player).setVideoSurface(restoredSurface);
    }

    @Test
    public void rotationIsCorrectedOnlyForBackendsThatNeedIt() {
        when(producer.handlesCropAndRotation()).thenReturn(false);
        for (int rotation : new int[] {0, 90, 180, 270}) {
            assertEquals(rotation, output.rotationCorrection(rotation));
        }
        assertEquals(0, output.rotationCorrection(45));

        when(producer.handlesCropAndRotation()).thenReturn(true);
        for (int rotation : new int[] {0, 90, 180, 270}) {
            assertEquals(0, output.rotationCorrection(rotation));
        }
        verifyNoInteractions(player);
    }
}
