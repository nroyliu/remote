package com.remotedesk.remotedesk_mobile

import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import java.nio.ByteBuffer
import java.util.concurrent.FutureTask
import java.util.concurrent.atomic.AtomicInteger

/** Each video packet contains a 9-byte header and one Annex B access unit. */
class AvcTexture(
    private val entry: TextureRegistry.SurfaceProducer,
    private val channel: MethodChannel,
) {
    val id = entry.id()
    private val main = Handler(Looper.getMainLooper())
    private val thread = HandlerThread("RemoteDesk AVC").apply { start() }
    private val worker = Handler(thread.looper)
    private val queued = AtomicInteger()
    private var codec: MediaCodec? = null
    private var width = 0
    private var height = 0
    private var closed = false
    private var failed = false

    fun submit(packet: ByteArray) {
        if (closed || failed) return
        // Dropping an arbitrary P-frame corrupts the remaining GOP. Fall back instead.
        if (queued.get() >= 8) {
            fail()
            return
        }
        queued.incrementAndGet()
        worker.post {
            try {
                decode(packet)
            } catch (_: Exception) {
                main.post { fail() }
            } finally {
                queued.decrementAndGet()
            }
        }
    }

    private fun fail() {
        if (closed || failed) return
        failed = true
        channel.invokeMethod("error", id)
    }

    private fun decode(packet: ByteArray) {
        val header = ByteBuffer.wrap(packet)
        val key = header.get().toInt() == 2
        val w = header.int
        val h = header.int
        require(w in 1..8192 && h in 1..8192 && header.hasRemaining())
        if (codec == null || width != w || height != h) {
            if (!key) return
            codec?.release()
            codec = null
            width = w
            height = h
            // SurfaceProducer owns the decoder surface. On Vulkan it imports hardware
            // buffers directly, avoiding a GL framebuffer sized to the zoomed desktop.
            val output = FutureTask {
                check(!closed)
                entry.setSize(w, h)
                entry.surface
            }
            main.post(output)
            val surface = output.get()
            val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, w, h)
            if (Build.VERSION.SDK_INT >= 30) format.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
            val decoder = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
            codec = decoder
            decoder.configure(format, surface, null, 0)
            decoder.start()
        }
        val decoder = checkNotNull(codec)
        worker.removeCallbacks(drain)
        renderReady(decoder)
        val index = decoder.dequeueInputBuffer(30_000)
        check(index >= 0)
        val size = header.remaining()
        checkNotNull(decoder.getInputBuffer(index)).put(header)
        decoder.queueInputBuffer(index, 0, size, System.nanoTime() / 1000, 0)
        // The last frame of a static desktop must render even if no more packets arrive.
        drainUntil = android.os.SystemClock.uptimeMillis() + 250
        worker.post(drain)
    }

    private var drainUntil = 0L
    private val drain = object : Runnable {
        override fun run() {
            val decoder = codec ?: return
            try {
                renderReady(decoder)
                if (android.os.SystemClock.uptimeMillis() < drainUntil) worker.postDelayed(this, 5)
            } catch (_: Exception) {
                main.post { fail() }
            }
        }
    }

    private fun renderReady(decoder: MediaCodec) {
        val info = MediaCodec.BufferInfo()
        while (true) {
            val index = decoder.dequeueOutputBuffer(info, 0)
            if (index == MediaCodec.INFO_TRY_AGAIN_LATER) return
            if (index < 0) continue
            val render = info.size > 0
            decoder.releaseOutputBuffer(index, render)
            if (render) main.post { if (!closed) channel.invokeMethod("rendered", id) }
        }
    }

    fun close() {
        if (closed) return
        closed = true
        worker.removeCallbacksAndMessages(null)
        worker.post {
            try {
                codec?.release()
            } finally {
                codec = null
                main.post { entry.release() }
                thread.quitSafely()
            }
        }
    }
}
