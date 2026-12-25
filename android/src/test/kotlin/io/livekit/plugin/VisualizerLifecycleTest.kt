/*
 * Copyright 2026 LiveKit, Inc.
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

import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import java.nio.ByteBuffer
import org.mockito.ArgumentMatchers.eq
import org.mockito.ArgumentMatchers.isNull
import org.mockito.Mockito.doThrow
import org.mockito.Mockito.mock
import org.mockito.Mockito.mockConstruction
import org.mockito.Mockito.mockStatic
import org.mockito.Mockito.times
import org.mockito.Mockito.verify
import org.mockito.Mockito.verifyNoInteractions
import org.mockito.Mockito.`when`
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class VisualizerLifecycleTest {
  @Test
  fun `queued visualizer callbacks are dropped after stop`() {
  mockStatic<Looper>(Looper::class.java).use { loopers ->
      loopers.`when`<Looper> { Looper.getMainLooper() }.thenReturn(mock(Looper::class.java))
      val callbacks = mutableListOf<Runnable>()
      mockConstruction(Handler::class.java) { handler, _ ->
          org.mockito.Mockito.doAnswer { invocation ->
              callbacks += invocation.getArgument<Runnable>(0)
              true
          }.`when`(handler).post(org.mockito.ArgumentMatchers.any(Runnable::class.java))
      }.use {
          mockConstruction(FFTAudioAnalyzer::class.java).use { analyzers ->
              val track = mock(LKAudioTrack::class.java)
              val visualizer = Visualizer(2, false, false, track, mock(BinaryMessenger::class.java), "visualizer")
              val analyzer = analyzers.constructed().single()
              `when`(track.id()).thenReturn("track")
              `when`(analyzer.fft).thenReturn(FloatArray(160))
              val sink = mock(io.flutter.plugin.common.EventChannel.EventSink::class.java)
              visualizer.start()
              visualizer.onListen(null, sink)
              visualizer.onData(ByteBuffer.allocate(0), 16, 48000, 1, 0, 0)
              visualizer.stop()
              callbacks.single().run()

              verifyNoInteractions(sink)
          }
      }
  }
  }

  @Test
  fun `queued callbacks read the latest bands at dispatch`() {
  mockStatic<Looper>(Looper::class.java).use { loopers ->
      loopers.`when`<Looper> { Looper.getMainLooper() }.thenReturn(mock(Looper::class.java))
      val callbacks = mutableListOf<Runnable>()
      mockConstruction(Handler::class.java) { handler, _ ->
          org.mockito.Mockito.doAnswer { invocation ->
              callbacks += invocation.getArgument<Runnable>(0)
              true
          }.`when`(handler).post(org.mockito.ArgumentMatchers.any(Runnable::class.java))
      }.use {
          mockConstruction(FFTAudioAnalyzer::class.java).use { analyzers ->
              val track = mock(LKAudioTrack::class.java)
              `when`(track.id()).thenReturn("track")
              val visualizer = Visualizer(2, false, false, track, mock(BinaryMessenger::class.java), "visualizer")
              val analyzer = analyzers.constructed().single()
              val quiet = FloatArray(160)
              val loud = FloatArray(160).also { it[20] = 100f }
              `when`(analyzer.fft).thenReturn(quiet, quiet, loud)
              val sink = mock(io.flutter.plugin.common.EventChannel.EventSink::class.java)
              val emitted = mutableListOf<FloatArray>()
              org.mockito.Mockito.doAnswer { invocation ->
                  emitted += invocation.getArgument<FloatArray>(0)
                  null
              }.`when`(sink).success(org.mockito.ArgumentMatchers.any())
              visualizer.start()
              visualizer.onListen(null, sink)
              visualizer.onData(ByteBuffer.allocate(0), 16, 48000, 1, 0, 0)
              callbacks.removeAt(0).run()
              val quietBands = emitted.single().copyOf()

              repeat(2) { visualizer.onData(ByteBuffer.allocate(0), 16, 48000, 1, 0, 0) }
              assertEquals(2, callbacks.size)
              callbacks.forEach { it.run() }

              assertEquals(3, emitted.size)
              assertFalse(quietBands.contentEquals(emitted[1]))
              assertTrue(emitted[1].contentEquals(emitted[2]))
              visualizer.stop()
          }
      }
  }
  }

  @Test
  fun `stop disables callbacks and independently retries failed sink removal`() {
    mockConstruction(FFTAudioAnalyzer::class.java).use { analyzers ->
      val track = mock(LKAudioTrack::class.java)
      val messenger = mock(BinaryMessenger::class.java)
      `when`(track.id()).thenReturn("track")
      val visualizer = Visualizer(
        barCount = 7,
        isCentered = false,
        smoothTransition = false,
        audioTrack = track,
        binaryMessenger = messenger,
        visualizerId = "visualizer",
      )
      val analyzer = analyzers.constructed().single()
      val audioData = ByteBuffer.allocate(0)
      doThrow(IllegalStateException("callback after stop")).`when`(analyzer).queueInput(audioData)
      val failure = IllegalStateException("remove failed")
      doThrow(failure).doNothing().`when`(track).removeSink(visualizer)
      visualizer.start()

      assertFailsWith<IllegalStateException> { visualizer.stop() }
      assertTrue(visualizer.isStopping)
      visualizer.onListen(null, mock(io.flutter.plugin.common.EventChannel.EventSink::class.java))
      visualizer.onData(audioData, 16, 48000, 1, 0, 0)
      visualizer.stop()
      visualizer.stop()

      verify(analyzer, times(1)).release()
      verify(track, times(2)).removeSink(visualizer)
      verify(messenger).setMessageHandler(
        eq("io.livekit.audio.visualizer/eventChannel-track-visualizer"),
        isNull(),
      )
    }
  }

  @Test
  fun `failed startup retains sink ownership when cleanup also fails`() {
    mockConstruction(FFTAudioAnalyzer::class.java).use { analyzers ->
      val track = mock(LKAudioTrack::class.java)
      val messenger = mock(BinaryMessenger::class.java)
      `when`(track.id()).thenReturn("track")
      val visualizer = Visualizer(
        barCount = 7,
        isCentered = false,
        smoothTransition = false,
        audioTrack = track,
        binaryMessenger = messenger,
        visualizerId = "visualizer",
      )
      val analyzer = analyzers.constructed().single()
      verifyNoInteractions(track, messenger, analyzer)
      val startupFailure = IllegalStateException("add failed")
      val cleanupFailure = IllegalStateException("remove failed")
      doThrow(startupFailure).`when`(track).addSink(visualizer)
      doThrow(cleanupFailure).doNothing().`when`(track).removeSink(visualizer)

      val thrown = assertFailsWith<IllegalStateException> { visualizer.start() }
      assertTrue(visualizer.isStopping)
      assertTrue(thrown.suppressed.contains(cleanupFailure))
      verify(track, times(1)).removeSink(visualizer)
      verify(analyzer, times(1)).release()
      verify(messenger).setMessageHandler(
        eq("io.livekit.audio.visualizer/eventChannel-track-visualizer"),
        isNull(),
      )

      visualizer.stop()
      verify(track, times(2)).removeSink(visualizer)
      verify(analyzer, times(1)).release()
      verify(messenger).setMessageHandler(
        eq("io.livekit.audio.visualizer/eventChannel-track-visualizer"),
        isNull(),
      )
    }
  }
}
