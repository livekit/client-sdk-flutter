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

import androidx.test.ext.junit.runners.AndroidJUnit4
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.PI
import kotlin.math.sin
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class FFTAudioAnalyzerInstrumentedTest {
    @Test
    fun accumulatesHeapAndDirectBuffersWithoutChangingTheirState() {
        val analyzer = configured()
        try {
            val first = pcmBuffer(samples(201), direct = false).apply { position(2) }
            val second = pcmBuffer(samples(313), direct = true).apply { position(2) }
            val firstState = first.position() to first.limit()
            val secondState = second.position() to second.limit()

            analyzer.queueInput(first)
            assertEquals(null, analyzer.fft)
            analyzer.queueInput(second)

            assertNotNull(analyzer.fft)
            assertEquals(firstState, first.position() to first.limit())
            assertEquals(secondState, second.position() to second.limit())
        } finally {
            analyzer.release()
        }
    }

    @Test
    fun stereoInputProducesFftAndIgnoresIncompleteTrailingFrame() {
        val analyzer = configured(channels = 2)
        try {
            val signal = tone(bin = 11)
            val buffer = ByteBuffer.allocate((signal.size * 2 + 1) * 2).order(ByteOrder.nativeOrder())
            signal.forEach { sample ->
                buffer.putShort(sample)
                buffer.putShort(0)
            }
            buffer.putShort(12_345)
            buffer.flip()

            analyzer.queueInput(buffer)

            val output = analyzer.fft
            assertNotNull(output)
            assertEquals(11, peakBin(output!!))
        } finally {
            analyzer.release()
        }
    }

    @Test
    fun reconfigureDiscardsOldPartialWindowAndStartsFreshFft() {
        val analyzer = configured()
        try {
            analyzer.queueInput(pcmBuffer(tone(5).copyOfRange(0, 300), direct = false))
            assertEquals(null, analyzer.fft)

            analyzer.configure(AudioFormat(16, 48_000, 1))
            analyzer.queueInput(pcmBuffer(tone(13).copyOfRange(0, FFTAudioAnalyzer.SAMPLE_SIZE - 1), direct = true))
            assertEquals(null, analyzer.fft)
            analyzer.queueInput(pcmBuffer(shortArrayOf(0), direct = false))

            val output = analyzer.fft
            assertNotNull(output)
            assertEquals(13, peakBin(output!!))
        } finally {
            analyzer.release()
        }
    }

    @Test
    fun realFftHasExpectedPeakBinAndDominatesOtherBins() {
        val analyzer = configured()
        try {
            analyzer.queueInput(pcmBuffer(tone(8), direct = true))

            val output = analyzer.fft
            assertNotNull(output)
            val fft = output!!
            val magnitudes = (1 until FFTAudioAnalyzer.SAMPLE_SIZE / 2).map { bin -> magnitude(fft, bin) }
            val peak = magnitudes.indices.maxBy { magnitudes[it] } + 1
            val largestOtherBin = magnitudes.indices.filter { it + 1 != peak }.maxOf { magnitudes[it] }

            assertEquals(8, peak)
            assertTrue("Expected substantial energy at the signal bin", magnitude(fft, peak) > 100f)
            assertTrue("Expected the signal bin to dominate other bins", magnitude(fft, peak) > largestOtherBin * 10)
        } finally {
            analyzer.release()
        }
    }

    private fun configured(channels: Int = 1) = FFTAudioAnalyzer().apply {
        configure(AudioFormat(bitsPerSample = 16, sampleRate = 48_000, numberOfChannels = channels))
    }

    private fun samples(count: Int) = ShortArray(count) { if (it % 2 == 0) Short.MAX_VALUE else Short.MIN_VALUE }

    private fun tone(bin: Int) = ShortArray(FFTAudioAnalyzer.SAMPLE_SIZE) { index ->
        (Short.MAX_VALUE * sin(2.0 * PI * bin * index / FFTAudioAnalyzer.SAMPLE_SIZE)).toInt().toShort()
    }

    private fun magnitude(output: FloatArray, bin: Int): Float {
        val real = output[bin * 2]
        val imaginary = output[bin * 2 + 1]
        return kotlin.math.hypot(real, imaginary)
    }

    private fun peakBin(output: FloatArray) =
        (1 until FFTAudioAnalyzer.SAMPLE_SIZE / 2).maxBy { magnitude(output, it) }

    private fun pcmBuffer(samples: ShortArray, direct: Boolean): ByteBuffer {
        val buffer = if (direct) ByteBuffer.allocateDirect(samples.size * 2) else ByteBuffer.allocate(samples.size * 2)
        buffer.order(ByteOrder.nativeOrder())
        samples.forEach(buffer::putShort)
        return buffer.flip() as ByteBuffer
    }
}
