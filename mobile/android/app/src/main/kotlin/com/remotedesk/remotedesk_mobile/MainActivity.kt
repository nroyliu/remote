package com.remotedesk.remotedesk_mobile

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var video: AvcTexture? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "remotedesk/avc")
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "open" -> {
                    video?.close()
                    val texture = AvcTexture(flutterEngine.renderer.createSurfaceProducer(), channel)
                    video = texture
                    result.success(texture.id)
                }
                "frame" -> {
                    val texture = video
                    if (texture != null && call.argument<Number>("id")?.toLong() == texture.id) {
                        texture.submit(call.argument<ByteArray>("packet")!!)
                    }
                    result.success(null)
                }
                "close" -> {
                    if (video?.id == (call.arguments as Number).toLong()) {
                        video?.close()
                        video = null
                    }
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        video?.close()
        video = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
