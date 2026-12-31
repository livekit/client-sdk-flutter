/*
 * Copyright 2024 LiveKit, Inc.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

package io.livekit.plugin

import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertTrue

class FFTAudioAnalyzerTest {
    @Test
    fun configureRejectsUnsupportedPcmFormats() {
        val analyzer = FFTAudioAnalyzer()

        listOf(
            AudioFormat(bitsPerSample = 8, sampleRate = 48_000, numberOfChannels = 1),
            AudioFormat(bitsPerSample = 16, sampleRate = 0, numberOfChannels = 1),
            AudioFormat(bitsPerSample = 16, sampleRate = 48_000, numberOfChannels = 3),
        ).forEach { format ->
            assertFailsWith<IllegalArgumentException> {
                analyzer.configure(format)
            }
        }
    }

    @Test
    fun accumulatesNormalizedMonoSamplesFromHeapAndDirectBuffers() {
        val samples = shortArrayOf(Short.MIN_VALUE, 0, Short.MAX_VALUE)

        for (buffer in listOf(bufferOf(samples), bufferOf(samples, direct = true))) {
            val windows = mutableListOf<FloatArray>()
            val accumulator = PcmAccumulator(samples.size)
            accumulator.queueInput(buffer, channels = 1) { windows += it.copyOf() }
            accumulator.queueInput(bufferOf(shortArrayOf(4)), channels = 1) { windows += it.copyOf() }

            assertEquals(1, windows.size)
            assertEquals(Short.MIN_VALUE.toFloat() / Short.MAX_VALUE, windows.single()[0])
            assertEquals(0f, windows.single()[1])
            assertTrue(windows.single()[2] in 0.9999f..1f)
            assertEquals(0, buffer.position())
            assertEquals(buffer.limit(), buffer.capacity())
        }
    }

    @Test
    fun respectsOffsetAndLimitAndUsesFirstStereoChannel() {
        val buffer = bufferOf(shortArrayOf(111, 1000, -222, -2000, 333, 3000))
        buffer.position(2)
        buffer.limit(10)
        val windows = mutableListOf<FloatArray>()

        val accumulator = PcmAccumulator(2)
        accumulator.queueInput(buffer, channels = 2) { windows += it.copyOf() }
        accumulator.queueInput(bufferOf(shortArrayOf(3000, 4000)), channels = 2) { windows += it.copyOf() }

        assertEquals(listOf(1000 / 32767f, -2000 / 32767f), windows.single().toList())
        assertEquals(2, buffer.position())
        assertEquals(10, buffer.limit())
    }

    @Test
    fun readsReadOnlySlicedDirectBufferFromPositionToLimit() {
        val source = bufferOf(shortArrayOf(111, 1000, -2000, 3000, 333), direct = true)
        source.position(2)
        source.limit(10)
        val buffer = source.slice().asReadOnlyBuffer().order(ByteOrder.nativeOrder())
        buffer.position(2)
        buffer.limit(6)
        val windows = mutableListOf<FloatArray>()

        val accumulator = PcmAccumulator(2)
        accumulator.queueInput(buffer, channels = 1) { windows += it.copyOf() }
        accumulator.queueInput(bufferOf(shortArrayOf(4000)), channels = 1) { windows += it.copyOf() }

        assertEquals(listOf(-2000 / 32767f, 3000 / 32767f), windows.single().toList())
        assertEquals(2, buffer.position())
        assertEquals(6, buffer.limit())
    }

    @Test
    fun retainsExactlyFullWindowUntilNextFrameAndKeepsOnePendingSample() {
        val accumulator = PcmAccumulator(512)
        val windows = mutableListOf<FloatArray>()

        accumulator.queueInput(bufferOf(ShortArray(512) { it.toShort() }), 1) { windows += it.copyOf() }
        assertTrue(windows.isEmpty())

        accumulator.queueInput(bufferOf(shortArrayOf(512)), 1) { windows += it.copyOf() }
        assertEquals(1, windows.size)
        assertEquals(512, windows.single().size)
        assertEquals(511, (windows.single().last() * 32767).toInt())

        accumulator.queueInput(bufferOf(ShortArray(512) { (it + 513).toShort() }), 1) { windows += it.copyOf() }
        assertEquals(2, windows.size)
        assertEquals(512, windows.last().size)
        assertEquals(512, (windows.last().first() * 32767).toInt())
    }

    @Test
    fun carriesPartialWindowsAndEmitsMultipleWindows() {
        val accumulator = PcmAccumulator(3)
        val windows = mutableListOf<FloatArray>()
        accumulator.queueInput(bufferOf(shortArrayOf(1, 2)), 1) { windows += it.copyOf() }
        assertTrue(windows.isEmpty())
        accumulator.queueInput(bufferOf(shortArrayOf(3, 4, 5, 6, 7, 8)), 1) { windows += it.copyOf() }

        assertEquals(listOf(listOf(1, 2, 3), listOf(4, 5, 6)), windows.map { window ->
            window.map { (it * 32767).toInt() }
        })
    }

    @Test
    fun discardsIncompleteFrames() {
        val accumulator = PcmAccumulator(2)
        val windows = mutableListOf<FloatArray>()
        accumulator.queueInput(bufferOf(shortArrayOf(10, 20, 30)), 2) { windows += it.copyOf() }
        accumulator.queueInput(bufferOf(shortArrayOf(40, 50, 60, 70)), 2) { windows += it.copyOf() }

        assertEquals(listOf(10, 40), windows.single().map { (it * 32767).toInt() })
    }

    @Test
    fun resetDiscardsPartialWindow() {
        val accumulator = PcmAccumulator(2)
        val windows = mutableListOf<FloatArray>()
        accumulator.queueInput(bufferOf(shortArrayOf(10)), 1) { windows += it.copyOf() }
        accumulator.reset()
        accumulator.queueInput(bufferOf(shortArrayOf(20, 30, 40)), 1) { windows += it.copyOf() }

        assertEquals(listOf(20, 30), windows.single().map { (it * 32767).toInt() })
    }

    @Test
    fun throwingWindowCallbackDoesNotRetainEmittedWindow() {
        val accumulator = PcmAccumulator(2)
        accumulator.queueInput(bufferOf(shortArrayOf(1, 2)), 1) { error("Exactly full window should be retained") }
        assertFailsWith<IllegalStateException> {
            accumulator.queueInput(bufferOf(shortArrayOf(3)), 1) { throw IllegalStateException() }
        }
        val windows = mutableListOf<FloatArray>()
        accumulator.queueInput(bufferOf(shortArrayOf(4, 5, 6)), 1) { windows += it.copyOf() }

        assertEquals(listOf(4, 5), windows.single().map { (it * 32767).toInt() })
    }

    private fun bufferOf(samples: ShortArray, direct: Boolean = false): ByteBuffer {
        val buffer =
            (if (direct) ByteBuffer.allocateDirect(samples.size * 2) else ByteBuffer.allocate(samples.size * 2))
                .order(ByteOrder.nativeOrder())
        samples.forEach(buffer::putShort)
        buffer.flip()
        return buffer
    }
}
