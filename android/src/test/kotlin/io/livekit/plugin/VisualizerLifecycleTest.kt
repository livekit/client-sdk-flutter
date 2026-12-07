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

import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import org.mockito.ArgumentMatchers.eq
import org.mockito.ArgumentMatchers.isNull
import org.mockito.Mockito.doAnswer
import org.mockito.Mockito.mock
import org.mockito.Mockito.never
import org.mockito.Mockito.times
import org.mockito.Mockito.verify
import org.mockito.Mockito.`when`
import org.webrtc.AudioTrackSink
import kotlin.test.Test
import kotlin.test.assertFalse
import kotlin.test.assertSame
import kotlin.test.assertTrue
import kotlin.test.assertFailsWith
import java.nio.ByteBuffer
import java.util.concurrent.atomic.AtomicInteger

class VisualizerLifecycleTest {
  @Test
  fun `stop completes remaining cleanup when removeSink throws and can be retried`() {
    val track = mock(LKAudioTrack::class.java)
    `when`(track.id()).thenReturn("track-id")
    val messenger = mock(BinaryMessenger::class.java)
    val analyzer = FakeAnalyzer()
    val removeAttempts = AtomicInteger()
    val visualizer = Visualizer(7, true, true, track, messenger, "visualizer-id", analyzer)
    doAnswer {
      if (removeAttempts.getAndIncrement() == 0) throw IllegalStateException("first removal fails")
      null
    }.`when`(track).removeSink(visualizer)

    assertFailsWith<IllegalStateException> { visualizer.stop() }
    visualizer.stop()
    visualizer.stop()

    verify(track, times(2)).removeSink(visualizer)
    verify(messenger, times(1)).setMessageHandler(eq("io.livekit.audio.visualizer/eventChannel-track-id-visualizer-id"), isNull())
    kotlin.test.assertEquals(1, analyzer.releaseCount)
  }

  @Test
  fun `stop handler reports failure and retains visualizer for retry`() {
    val track = TestAudioTrack("track-id", failRemoval = true)
    val processors = AudioProcessors(track)
    val messenger = mock(BinaryMessenger::class.java)
    val visualizer = Visualizer(7, true, true, track, messenger, "visualizer-id", FakeAnalyzer())
    processors.visualizers["visualizer-id"] = visualizer
    val result = mock(MethodChannel.Result::class.java)
    val registry = mutableMapOf("track-id" to processors)

    LiveKitPlugin.stopVisualizer("track-id", "visualizer-id", registry, result)

    verify(result).error(eq("VISUALIZER_ERROR"), eq("Failed to stop visualizer: sink removal failed"), isNull())
    verify(result, never()).success(null)
    assertSame(visualizer, processors.visualizers["visualizer-id"])
  }

  @Test
  fun `active visualizer prevents processor from switching to a replacement track`() {
    val original = TestAudioTrack("original")
    val processors = AudioProcessors(original)
    val messenger = mock(BinaryMessenger::class.java)
    val visualizer = Visualizer(7, true, true, original, messenger, "visualizer-id", FakeAnalyzer())
    processors.visualizers["visualizer"] = visualizer

    assertTrue(processors.canUseTrack(TestAudioTrack("original")))
    assertFalse(processors.canUseTrack(TestAudioTrack("replacement")))
    assertSame(visualizer, processors.visualizers["visualizer"])

    processors.visualizers.clear()
    assertTrue(processors.canUseTrack(TestAudioTrack("replacement")))
  }

  private class FakeAnalyzer : VisualizerAnalyzer {
    override val fft: FloatArray? = null
    var releaseCount = 0

    override fun configure(format: AudioFormat) = Unit
    override fun queueInput(input: ByteBuffer) = Unit
    override fun release() {
      releaseCount++
    }
  }

  private class TestAudioTrack(private val trackId: String, private val failRemoval: Boolean = false) : LKAudioTrack {
    override fun addSink(sink: AudioTrackSink?) = Unit
    override fun removeSink(sink: AudioTrackSink) {
      if (failRemoval) throw IllegalStateException("sink removal failed")
    }
    override fun id() = trackId
    override fun isSameTrack(other: LKAudioTrack) = other is TestAudioTrack && trackId == other.trackId
  }
}
