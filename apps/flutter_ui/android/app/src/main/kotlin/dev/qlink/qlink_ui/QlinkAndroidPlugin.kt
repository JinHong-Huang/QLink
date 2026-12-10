package dev.qlink.qlink_ui

import android.content.Context
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicLong

class QlinkAndroidPlugin(
    private val context: Context,
    private val textureRegistry: TextureRegistry
) : MethodChannel.MethodCallHandler, EventChannel.StreamHandler {

    companion object {
        private const val METHOD_CHANNEL = "qlink/android_remote"
        private const val EVENT_CHANNEL = "qlink/android_remote_events"
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val ioExecutor = Executors.newCachedThreadPool()
    private val decoders = ConcurrentHashMap<Long, QlinkVideoDecoder>()

    @Volatile
    private var eventSink: EventChannel.EventSink? = null

    fun register(engine: FlutterEngine) {
        MethodChannel(engine.dartExecutor.binaryMessenger, METHOD_CHANNEL)
            .setMethodCallHandler(this)
        EventChannel(engine.dartExecutor.binaryMessenger, EVENT_CHANNEL)
            .setStreamHandler(this)
    }

    fun dispose() {
        for ((handle, dec) in decoders) {
            QlinkNativeBridge.nativeStopSession(handle)
            dec.release()
        }
        decoders.clear()
        ioExecutor.shutdownNow()
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        eventSink = events
    }

    override fun onCancel(arguments: Any?) {
        eventSink = null
    }

    private fun emitEvent(map: Map<String, Any?>) {
        mainHandler.post {
            eventSink?.success(map)
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "getDataDir" -> {
                result.success(context.filesDir.absolutePath)
            }
            "discoverLan" -> {
                val timeoutMs = call.argument<Int>("timeoutMs") ?: 1000
                ioExecutor.execute {
                    val json = QlinkNativeBridge.nativeDiscoverLan(timeoutMs)
                    mainHandler.post { result.success(json) }
                }
            }
            "probeDevice" -> {
                val configJson = call.argument<String>("configJson") ?: "{}"
                ioExecutor.execute {
                    val json = QlinkNativeBridge.nativeProbeDevice(configJson)
                    mainHandler.post { result.success(json) }
                }
            }
            "startRemoteControl" -> {
                val configJson = call.argument<String>("configJson")
                if (configJson.isNullOrBlank()) {
                    result.error("INVALID_ARGS", "missing configJson", null)
                    return
                }
                val handleAtomic = AtomicLong(0L)
                val readyLatch = CountDownLatch(1)
                val decoder = QlinkVideoDecoder(
                    textureRegistry = textureRegistry,
                    onVideoSizeChanged = { w, h, codecLabel ->
                        readyLatch.await()
                        emitEvent(
                            mapOf(
                                "type" to "video_size",
                                "handle" to handleAtomic.get(),
                                "width" to w,
                                "height" to h,
                                "codecLabel" to codecLabel
                            )
                        )
                    },
                    onRequestKeyframe = {
                        val h = handleAtomic.get()
                        if (h > 0L) {
                            QlinkNativeBridge.nativeRequestKeyframe(h)
                        }
                    },
                    onCodecFallback = { codec ->
                        val h = handleAtomic.get()
                        if (h > 0L) {
                            QlinkNativeBridge.nativeSendPolicyJson(h, """{"codec":"$codec"}""")
                        }
                    }
                )

                val callback = object : QlinkSessionCallback {
                    override fun onConnected(peerMetaJson: String) {
                        readyLatch.await()
                        emitEvent(
                            mapOf(
                                "type" to "connected",
                                "handle" to handleAtomic.get(),
                                "payload" to peerMetaJson
                            )
                        )
                    }

                    override fun onVideoFrame(
                        kind: Int,
                        width: Int,
                        height: Int,
                        tsMs: Long,
                        payload: ByteArray
                    ) {
                        decoder.decodeFrame(kind, width, height, tsMs, payload)
                    }

                    override fun onTelemetry(telemetryJson: String) {
                        readyLatch.await()
                        emitEvent(
                            mapOf(
                                "type" to "telemetry",
                                "handle" to handleAtomic.get(),
                                "payload" to telemetryJson
                            )
                        )
                    }

                    override fun onError(message: String) {
                        readyLatch.await()
                        emitEvent(
                            mapOf(
                                "type" to "error",
                                "handle" to handleAtomic.get(),
                                "message" to message
                            )
                        )
                    }

                    override fun onClosed(reason: String) {
                        readyLatch.await()
                        val h = handleAtomic.get()
                        decoders.remove(h)?.release()
                        emitEvent(
                            mapOf(
                                "type" to "closed",
                                "handle" to h,
                                "reason" to reason
                            )
                        )
                    }
                }

                val handle = QlinkNativeBridge.nativeStartRemoteControl(configJson, callback)
                if (handle == 0L) {
                    readyLatch.countDown()
                    decoder.release()
                    result.error("START_FAILED", "failed to start native remote control", null)
                    return
                }
                decoders[handle] = decoder
                handleAtomic.set(handle)
                readyLatch.countDown()
                result.success(
                    mapOf(
                        "handle" to handle,
                        "textureId" to decoder.textureId
                    )
                )
            }
            "sendMouseMove" -> {
                val handle = call.argument<Number>("handle")?.toLong() ?: 0L
                val x = call.argument<Number>("x")?.toInt() ?: 0
                val y = call.argument<Number>("y")?.toInt() ?: 0
                val relative = call.argument<Boolean>("relative") ?: true
                result.success(QlinkNativeBridge.nativeSendMouseMove(handle, x, y, relative))
            }
            "sendInput" -> {
                val handle = call.argument<Number>("handle")?.toLong() ?: 0L
                val json = call.argument<String>("json") ?: "{}"
                result.success(QlinkNativeBridge.nativeSendInputJson(handle, json))
            }
            "sendPolicy" -> {
                val handle = call.argument<Number>("handle")?.toLong() ?: 0L
                val json = call.argument<String>("json") ?: "{}"
                result.success(QlinkNativeBridge.nativeSendPolicyJson(handle, json))
            }
            "requestKeyframe" -> {
                val handle = call.argument<Number>("handle")?.toLong() ?: 0L
                result.success(QlinkNativeBridge.nativeRequestKeyframe(handle))
            }
            "stopRemoteControl" -> {
                val handle = call.argument<Number>("handle")?.toLong() ?: 0L
                val ok = QlinkNativeBridge.nativeStopSession(handle)
                decoders.remove(handle)?.release()
                result.success(ok)
            }
            else -> result.notImplemented()
        }
    }
}
