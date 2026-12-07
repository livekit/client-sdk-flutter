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
 *
 * Originally adapted from: https://github.com/dzolnai/ExoVisualizer
 *
 * MIT License
 *
 * Copyright (c) 2019 Dániel Zolnai
 *
 * Permission is hereby granted, free of charge, to any person obtaining a copy
 * of this software and associated documentation files (the "Software"), to deal
 * in the Software without restriction, including without limitation the rights
 * to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
 * copies of the Software, and to permit persons to whom the Software is
 * furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be included in all
 * copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 * IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 * AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 * LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
 * OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
 * SOFTWARE.
 */

package io.livekit.plugin

import com.paramsen.noise.Noise
import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * A Fast Fourier Transform analyzer for audio bytes.
 *
 * Use [queueInput] to add audio bytes, and collect on [fftFlow]
 * to receive the analyzed frequencies.
 */
class FFTAudioAnalyzer {

    companion object {
        const val SAMPLE_SIZE = 512
        private const val SHORT_SIZE = 2
    }

    private var noise: Noise? = null
    private var inputAudioFormat: AudioFormat? = null
    private var sampleCount = 0
    private val src = FloatArray(SAMPLE_SIZE)

    /**
     * A flow of frequencies for the audio bytes given through [queueInput].
     */
    @Volatile
    var fft: FloatArray? = null
        private set

    @Synchronized
    fun configure(inputAudioFormat: AudioFormat) {
        require(inputAudioFormat.bitsPerSample == 16) { "Only 16-bit PCM is supported" }
        require(inputAudioFormat.sampleRate > 0) { "Sample rate must be positive" }
        require(inputAudioFormat.numberOfChannels in 1..2) { "Only mono and stereo PCM are supported" }

        val newNoise = Noise.real(SAMPLE_SIZE)
        noise?.close()
        noise = newNoise
        this.inputAudioFormat = inputAudioFormat
        sampleCount = 0
        fft = null
    }

    @Synchronized
    fun release() {
        noise?.close()
        noise = null
        inputAudioFormat = null
        sampleCount = 0
        fft = null
    }

    /**
     * Add audio bytes to be processed.
     */
    @Synchronized
    fun queueInput(inputBuffer: ByteBuffer) {
        val format = inputAudioFormat ?: return
        val analyzer = noise ?: return
        val frameSize = SHORT_SIZE * format.numberOfChannels
        val frameCount = (inputBuffer.limit() - inputBuffer.position()) / frameSize
        val inputSamples = inputBuffer.duplicate().order(ByteOrder.nativeOrder())
        var position = inputBuffer.position()

        repeat(frameCount) {
            val sample = inputSamples.getShort(position)
            src[sampleCount++] = sample.toFloat() / Short.MAX_VALUE
            position += frameSize

            if (sampleCount == SAMPLE_SIZE) {
                fft = analyzer.fft(src, FloatArray(SAMPLE_SIZE + 2))
                sampleCount = 0
            }
        }
    }
}

data class AudioFormat(val bitsPerSample: Int, val sampleRate: Int, val numberOfChannels: Int)