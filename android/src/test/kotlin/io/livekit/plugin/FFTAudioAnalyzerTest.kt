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

import kotlin.test.Test
import kotlin.test.assertFailsWith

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
}
