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

import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.mockito.ArgumentMatchers.eq
import org.mockito.ArgumentMatchers.isNull
import org.mockito.Mockito.doThrow
import org.mockito.Mockito.mock

import org.mockito.Mockito.times
import org.mockito.Mockito.verify
import org.mockito.Mockito.`when`
import kotlin.test.Test
import kotlin.test.assertFailsWith
import kotlin.test.assertSame
import kotlin.test.assertTrue

class AudioProcessorsTest {
  @Test
  fun `cleanup attempts every renderer and retains failed ownership for retry`() {
    val failedTrack = mock(LKAudioTrack::class.java)
    val completedTrack = mock(LKAudioTrack::class.java)
    val processors = AudioProcessors(failedTrack)
    val failedRenderer = AudioRenderer(failedTrack, mock(BinaryMessenger::class.java), "failed", RendererAudioFormat(16, 48000, 1))
    val completedRenderer = AudioRenderer(completedTrack, mock(BinaryMessenger::class.java), "completed", RendererAudioFormat(16, 48000, 1))
    val rendererFailure = IllegalStateException("detach failed")

    processors.renderers["failed"] = failedRenderer
    processors.renderers["completed"] = completedRenderer
    doThrow(rendererFailure).`when`(failedTrack).removeSink(failedRenderer)

    val failure = assertFailsWith<IllegalStateException> { processors.cleanup() }

    assertSame(rendererFailure, failure)
    assertSame(failedRenderer, processors.renderers["failed"])
    assertSame(null, processors.renderers["completed"])
    verify(failedTrack).removeSink(failedRenderer)
    verify(completedTrack).removeSink(completedRenderer)

    assertFailsWith<IllegalStateException> { processors.cleanup() }

    verify(failedTrack, times(2)).removeSink(failedRenderer)
  }

  @Test
  fun `failed visualizer startup remains registered until explicit stop succeeds`() {
    val track = mock(LKAudioTrack::class.java)
    val messenger = mock(BinaryMessenger::class.java)
    val processors = AudioProcessors(track)
    val cache = mutableMapOf("track" to processors)
    val plugin = pluginWith(messenger, cache)

    val startupFailure = IllegalStateException("startup failed")
    val cleanupFailure = IllegalStateException("cleanup failed")
    `when`(track.id()).thenReturn("track")
    doThrow(startupFailure).`when`(messenger).setMessageHandler(
      eq("io.livekit.audio.visualizer/eventChannel-track-viz"),
      org.mockito.ArgumentMatchers.any(BinaryMessenger.BinaryMessageHandler::class.java),
    )
    doThrow(cleanupFailure).doThrow(cleanupFailure).doNothing().`when`(messenger).setMessageHandler(
      eq("io.livekit.audio.visualizer/eventChannel-track-viz"),
      isNull(),
    )

    run {
      val startResult = mock(MethodChannel.Result::class.java)
      plugin.invokeVisualizerHandler(
        "handleStartVisualizer",
        MethodCall("startVisualizer", mapOf("trackId" to "track", "visualizerId" to "viz")),
        startResult,
      )

      val visualizer = processors.visualizers["viz"]
      assertTrue(visualizer?.isStopping == true)
      verify(startResult).error(eq("VISUALIZER_ERROR"), eq("Failed to create visualizer: startup failed"), isNull())

      val failedStopResult = mock(MethodChannel.Result::class.java)
      plugin.invokeVisualizerHandler(
        "handleStopVisualizer",
        MethodCall("stopVisualizer", mapOf("trackId" to "track", "visualizerId" to "viz")),
        failedStopResult,
      )
      assertSame(visualizer, processors.visualizers["viz"])
      verify(failedStopResult).error(eq("VISUALIZER_ERROR"), eq("Failed to stop visualizer: cleanup failed"), isNull())

      val stoppedResult = mock(MethodChannel.Result::class.java)
      plugin.invokeVisualizerHandler(
        "handleStopVisualizer",
        MethodCall("stopVisualizer", mapOf("trackId" to "track", "visualizerId" to "viz")),
        stoppedResult,
      )
      assertTrue(processors.visualizers.isEmpty())
      assertTrue(cache.isEmpty())
      verify(stoppedResult).success(null)
      verify(messenger).setMessageHandler(
        eq("io.livekit.audio.visualizer/eventChannel-track-viz"),
        org.mockito.ArgumentMatchers.any(BinaryMessenger.BinaryMessageHandler::class.java),
      )
      verify(messenger, times(3)).setMessageHandler(
        eq("io.livekit.audio.visualizer/eventChannel-track-viz"),
        isNull(),
      )
    }
  }

  @Test
  fun `failed visualizer startup removes registry entry when cleanup completed`() {
    val track = mock(LKAudioTrack::class.java)
    val messenger = mock(BinaryMessenger::class.java)
    val processors = AudioProcessors(track)
    val cache = mutableMapOf("track" to processors)
    val plugin = pluginWith(messenger, cache)
    `when`(track.id()).thenReturn("track")
    doThrow(IllegalStateException("startup failed")).`when`(messenger).setMessageHandler(
      eq("io.livekit.audio.visualizer/eventChannel-track-viz"),
      org.mockito.ArgumentMatchers.any(BinaryMessenger.BinaryMessageHandler::class.java),
    )

    val startResult = mock(MethodChannel.Result::class.java)
    plugin.invokeVisualizerHandler(
      "handleStartVisualizer",
      MethodCall("startVisualizer", mapOf("trackId" to "track", "visualizerId" to "viz")),
      startResult,
    )

    assertTrue(processors.visualizers.isEmpty())
    assertTrue(cache.isEmpty())
    verify(startResult).error(eq("VISUALIZER_ERROR"), eq("Failed to create visualizer: startup failed"), isNull())
  }

  private fun pluginWith(messenger: BinaryMessenger, cache: MutableMap<String, AudioProcessors>): LiveKitPlugin {
    val unsafeClass = Class.forName("sun.misc.Unsafe")
    val unsafe = unsafeClass.getDeclaredField("theUnsafe").apply { isAccessible = true }.get(null)
    val plugin = unsafeClass.getMethod("allocateInstance", Class::class.java)
      .invoke(unsafe, LiveKitPlugin::class.java) as LiveKitPlugin
    plugin.javaClass.getDeclaredField("audioProcessors").apply {
      isAccessible = true
      set(plugin, cache)
    }
    plugin.javaClass.getDeclaredField("binaryMessenger").apply {
      isAccessible = true
      set(plugin, messenger)
    }
    return plugin
  }

  private fun LiveKitPlugin.invokeVisualizerHandler(name: String, call: MethodCall, result: MethodChannel.Result) {
    javaClass.getDeclaredMethod(name, MethodCall::class.java, MethodChannel.Result::class.java).apply {
      isAccessible = true
      invoke(this@invokeVisualizerHandler, call, result)
    }
  }
}
