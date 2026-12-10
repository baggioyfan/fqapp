package com.fqapp.fqapp

import android.util.Log
import androidx.media3.common.C
import androidx.media3.common.audio.AudioProcessingPipeline
import androidx.media3.common.audio.AudioProcessor
import androidx.media3.common.audio.BaseAudioProcessor
import com.google.common.collect.ImmutableList
import java.nio.ByteBuffer
import org.junit.Assert.assertEquals
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.After
import org.junit.Before
import org.junit.Test
import org.mockito.MockedStatic
import org.mockito.Mockito.mockStatic

class SpeechTempoProcessorTest {
    private lateinit var log: MockedStatic<Log>

    @Before fun setUp() { log = mockStatic(Log::class.java) }
    @After fun tearDown() { log.close() }

    @Test fun `upstream EOS can be delivered repeatedly while the tail is consumed`() {
        for (speed in listOf(1.6f, 3f)) {
            val native = EndingNative()
            val tempo = SpeechTempoProcessor(initialSpeed = speed, native = native)
            // Media3 can have an active trimming/conversion processor before WSOLA.
            val pipeline = AudioProcessingPipeline(ImmutableList.of(Passthrough(), tempo))
            pipeline.configure(AudioProcessor.AudioFormat(48000, 1, C.ENCODING_PCM_16BIT))
            pipeline.flush()
            pipeline.queueInput(ByteBuffer.wrap(byteArrayOf(1, 2, 3, 4)))
            val body = pipeline.output
            assertEquals(4, body.remaining())
            assertArrayEquals(byteArrayOf(1, 2, 3, 4), ByteArray(4).also(body::get))

            pipeline.queueEndOfStream()
            val tail = pipeline.output
            assertEquals(4, tail.remaining())
            // Leave output pending and poll again, as AudioTrack does under backpressure.
            assertEquals(4, pipeline.output.remaining())
            assertEquals(5.toByte(), tail.get())
            assertEquals(3, pipeline.output.remaining())
            assertArrayEquals(byteArrayOf(6, 7, 8), ByteArray(3).also(tail::get))
            assertEquals(0, pipeline.output.remaining())
            assertTrue(pipeline.isEnded)
            assertEquals(2, native.flushCalls) // One tail, then the terminal zero.
            assertEquals(0, native.processAfterFlush)
            pipeline.reset()
        }
    }

    @Test fun `flush permits a new stream after EOS without replaying the previous tail`() {
        val native = EndingNative()
        val processor = SpeechTempoProcessor(native = native)
        processor.configure(AudioProcessor.AudioFormat(48000, 1, C.ENCODING_PCM_16BIT))
        processor.flush()
        repeat(2) {
            processor.queueInput(ByteBuffer.wrap(byteArrayOf(1, 2)))
            assertEquals(2, processor.output.remaining())
            processor.queueEndOfStream()
            assertEquals(4, processor.output.remaining())
            processor.queueEndOfStream()
            assertEquals(0, processor.output.remaining())
            processor.queueInput(AudioProcessor.EMPTY_BUFFER)
            assertThrows(IllegalStateException::class.java) {
                processor.queueInput(ByteBuffer.wrap(byteArrayOf(1, 2)))
            }
            assertTrue(processor.isEnded)
            processor.flush()
        }
        assertEquals(4, native.flushCalls)
        assertEquals(0, native.processAfterFlush)
        processor.reset()
    }

    @Test fun `EOS still rejects an incomplete PCM frame`() {
        val processor = SpeechTempoProcessor(native = EndingNative())
        processor.configure(AudioProcessor.AudioFormat(48000, 1, C.ENCODING_PCM_16BIT))
        processor.flush()
        processor.queueInput(ByteBuffer.wrap(byteArrayOf(1)))
        val error = assertThrows(IllegalStateException::class.java) {
            processor.queueEndOfStream()
        }
        assertEquals("SpeechTempo ended with an incomplete PCM frame", error.message)
        processor.reset()
    }

    private class Passthrough : BaseAudioProcessor() {
        override fun onConfigure(format: AudioProcessor.AudioFormat) = format
        override fun queueInput(input: ByteBuffer) {
            replaceOutputBuffer(input.remaining()).apply { put(input); flip() }
        }
    }

    private class EndingNative : SpeechTempoNative {
        var flushCalls = 0
        var processAfterFlush = 0
        private var flushing = false
        private var tailDelivered = false

        override fun createChain(
            sampleRate: Int, channels: Int, tempo: Double, targetRate: Int,
        ): Int {
            flushing = false
            tailDelivered = false
            return 1
        }
        override fun destroy(handle: Int) = Unit
        override fun setTempo(handle: Int, tempo: Double) = 0
        override fun window(handle: Int) = 2048
        override fun process(handle: Int, src: ByteArray, dst: ByteArray): Int {
            if (flushing) {
                processAfterFlush++
                return -1 // Production JNI no longer accepts process after flushing.
            }
            src.copyInto(dst)
            return (src.size shl 16) or src.size
        }
        override fun flush(handle: Int, dst: ByteArray): Int {
            flushCalls++
            flushing = true
            if (tailDelivered) return 0
            tailDelivered = true
            byteArrayOf(5, 6, 7, 8).copyInto(dst)
            return 4
        }
    }
}
