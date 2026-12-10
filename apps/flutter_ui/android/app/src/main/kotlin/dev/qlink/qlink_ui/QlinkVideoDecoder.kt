package dev.qlink.qlink_ui

import android.graphics.BitmapFactory
import android.graphics.Rect
import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Build
import android.os.SystemClock
import android.util.Log
import io.flutter.view.TextureRegistry
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer

class QlinkVideoDecoder(
    textureRegistry: TextureRegistry,
    private val onVideoSizeChanged: (width: Int, height: Int, codecLabel: String) -> Unit,
    private val onRequestKeyframe: () -> Unit,
    private val onCodecFallback: (codec: String) -> Unit
) {
    companion object {
        private const val TAG = "QlinkVideoDecoder"
        private val START_CODE = byteArrayOf(0x00, 0x00, 0x00, 0x01)
    }

    private val lock = Any()
    private val surfaceProducer: TextureRegistry.SurfaceProducer = textureRegistry.createSurfaceProducer()
    val textureId: Long = surfaceProducer.id()

    private var codec: MediaCodec? = null
    private var codecMode: String = ""
    private var codecSig: String = ""
    private var gotKey: Boolean = false
    private var hevcFailed: Boolean = false
    private var fallbackRequested: Boolean = false
    private var lastWidth: Int = 0
    private var lastHeight: Int = 0
    private var lastKfReqMs: Long = 0
    private var released: Boolean = false
    private var surfaceAvailable: Boolean = true
    private val bufferInfo = MediaCodec.BufferInfo()

    init {
        surfaceProducer.setCallback(object : TextureRegistry.SurfaceProducer.Callback {
            override fun onSurfaceAvailable() {
                synchronized(lock) {
                    surfaceAvailable = true
                    gotKey = false
                    releaseCodecLocked()
                }
                maybeRequestKeyframe(force = true)
            }

            override fun onSurfaceCleanup() {
                synchronized(lock) {
                    surfaceAvailable = false
                    gotKey = false
                    releaseCodecLocked()
                }
            }
        })
    }

    fun decodeFrame(kind: Int, width: Int, height: Int, tsMs: Long, payload: ByteArray) {
        if (payload.isEmpty()) return
        if (kind == 0) {
            renderJpeg(payload)
            return
        }

        synchronized(lock) {
            if (released || !surfaceAvailable) return

            val isHevc = (kind == 3 || kind == 4)
            val isKey = (kind == 1 || kind == 3)

            if (isHevc && hevcFailed) {
                triggerH264FallbackLocked()
                return
            }

            if (isKey) {
                val nals = splitAnnexBNals(payload)
                val configured = if (isHevc) {
                    configureHevcLocked(nals, width, height)
                } else {
                    configureH264Locked(nals, width, height)
                }
                if (!configured) {
                    if (isHevc && hevcFailed) {
                        triggerH264FallbackLocked()
                    } else {
                        maybeRequestKeyframe(force = false)
                    }
                    return
                }
                gotKey = true
                feedMediaCodecLocked(payload, tsMs * 1000L, MediaCodec.BUFFER_FLAG_KEY_FRAME)
            } else {
                val expectedMode = if (isHevc) "hevc" else "h264"
                if (!gotKey || codec == null || codecMode != expectedMode) {
                    maybeRequestKeyframe(force = false)
                    return
                }
                feedMediaCodecLocked(payload, tsMs * 1000L, 0)
            }
        }
    }

    fun release() {
        synchronized(lock) {
            if (released) return
            released = true
            releaseCodecLocked()
            surfaceProducer.setCallback(null)
            surfaceProducer.release()
        }
    }

    private fun triggerH264FallbackLocked() {
        if (fallbackRequested) return
        fallbackRequested = true
        onCodecFallback("h264")
    }

    private fun maybeRequestKeyframe(force: Boolean) {
        val now = SystemClock.elapsedRealtime()
        if (!force && now - lastKfReqMs < 1000L) return
        lastKfReqMs = now
        onRequestKeyframe()
    }

    private fun releaseCodecLocked() {
        val c = codec
        codec = null
        codecSig = ""
        codecMode = ""
        if (c != null) {
            try {
                c.stop()
            } catch (_: Throwable) {
            }
            try {
                c.release()
            } catch (_: Throwable) {
            }
        }
    }

    private fun configureH264Locked(nals: List<ByteArray>, width: Int, height: Int): Boolean {
        val sps = nals.firstOrNull { it.isNotEmpty() && (it[0].toInt() and 0x1F) == 7 }
        val pps = nals.firstOrNull { it.isNotEmpty() && (it[0].toInt() and 0x1F) == 8 }
        if (sps == null || pps == null) return false

        val w = if (width > 0) width else 1920
        val h = if (height > 0) height else 1080
        val sig = "h264:${w}x${h}:${sps.size}:${pps.size}"
        if (codec != null && codecSig == sig) {
            return true
        }

        releaseCodecLocked()
        return try {
            surfaceProducer.setSize(w, h)
            val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, w, h)
            format.setByteBuffer("csd-0", ByteBuffer.wrap(START_CODE + sps))
            format.setByteBuffer("csd-1", ByteBuffer.wrap(START_CODE + pps))
            applyLowLatencyFormatOptions(format)

            val mc = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
            mc.configure(format, surfaceProducer.surface, null, 0)
            mc.start()
            codec = mc
            codecMode = "h264"
            codecSig = sig
            lastWidth = w
            lastHeight = h
            onVideoSizeChanged(w, h, "H.264 硬解")
            true
        } catch (t: Throwable) {
            Log.w(TAG, "Failed to init H.264 MediaCodec", t)
            releaseCodecLocked()
            false
        }
    }

    private fun configureHevcLocked(nals: List<ByteArray>, width: Int, height: Int): Boolean {
        val csdOut = ByteArrayOutputStream()
        var vpsLen = 0
        var spsLen = 0
        var ppsLen = 0
        for (nal in nals) {
            if (nal.isEmpty()) continue
            val nalType = (nal[0].toInt() ushr 1) and 0x3F
            if (nalType == 32 || nalType == 33 || nalType == 34) {
                csdOut.write(START_CODE)
                csdOut.write(nal)
                when (nalType) {
                    32 -> vpsLen += nal.size
                    33 -> spsLen += nal.size
                    34 -> ppsLen += nal.size
                }
            }
        }
        val csd0 = csdOut.toByteArray()
        if (csd0.isEmpty() || spsLen == 0) return false

        val w = if (width > 0) width else 1920
        val h = if (height > 0) height else 1080
        val sig = "hevc:${w}x${h}:${vpsLen}:${spsLen}:${ppsLen}"
        if (codec != null && codecSig == sig) {
            return true
        }

        releaseCodecLocked()
        return try {
            surfaceProducer.setSize(w, h)
            val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_HEVC, w, h)
            format.setByteBuffer("csd-0", ByteBuffer.wrap(csd0))
            applyLowLatencyFormatOptions(format)

            val mc = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_HEVC)
            mc.configure(format, surfaceProducer.surface, null, 0)
            mc.start()
            codec = mc
            codecMode = "hevc"
            codecSig = sig
            lastWidth = w
            lastHeight = h
            onVideoSizeChanged(w, h, "HEVC 硬解")
            true
        } catch (t: Throwable) {
            Log.w(TAG, "HEVC MediaCodec unsupported/failed, falling back to H.264", t)
            hevcFailed = true
            releaseCodecLocked()
            false
        }
    }

    private fun applyLowLatencyFormatOptions(format: MediaFormat) {
        if (Build.VERSION.SDK_INT >= 30) {
            format.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
        }
        if (Build.VERSION.SDK_INT >= 23) {
            format.setInteger(MediaFormat.KEY_OPERATING_RATE, Short.MAX_VALUE.toInt())
            format.setInteger(MediaFormat.KEY_PRIORITY, 0)
        }
    }

    private fun feedMediaCodecLocked(payload: ByteArray, ptsUs: Long, flags: Int) {
        val mc = codec ?: return
        try {
            val inIdx = mc.dequeueInputBuffer(8_000L)
            if (inIdx >= 0) {
                val inBuf = mc.getInputBuffer(inIdx)
                if (inBuf != null) {
                    inBuf.clear()
                    if (payload.size <= inBuf.capacity()) {
                        inBuf.put(payload)
                        mc.queueInputBuffer(inIdx, 0, payload.size, ptsUs, flags)
                    } else {
                        mc.queueInputBuffer(inIdx, 0, 0, ptsUs, 0)
                    }
                }
            }

            while (true) {
                val outIdx = mc.dequeueOutputBuffer(bufferInfo, 0L)
                when {
                    outIdx == MediaCodec.INFO_TRY_AGAIN_LATER -> break
                    outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                        val fmt = mc.outputFormat
                        val fw = fmt.getInteger(MediaFormat.KEY_WIDTH)
                        val fh = fmt.getInteger(MediaFormat.KEY_HEIGHT)
                        if (fw > 0 && fh > 0 && (fw != lastWidth || fh != lastHeight)) {
                            lastWidth = fw
                            lastHeight = fh
                            val lbl = if (codecMode == "hevc") "HEVC 硬解" else "H.264 硬解"
                            onVideoSizeChanged(fw, fh, lbl)
                        }
                    }
                    outIdx >= 0 -> {
                        mc.releaseOutputBuffer(outIdx, true)
                    }
                }
            }
        } catch (t: Throwable) {
            Log.w(TAG, "MediaCodec decode step error", t)
            gotKey = false
            if (codecMode == "hevc") {
                hevcFailed = true
                releaseCodecLocked()
                triggerH264FallbackLocked()
            } else {
                releaseCodecLocked()
                maybeRequestKeyframe(force = false)
            }
        }
    }

    private fun renderJpeg(payload: ByteArray) {
        val bmp = BitmapFactory.decodeByteArray(payload, 0, payload.size) ?: return
        synchronized(lock) {
            if (released || !surfaceAvailable) {
                bmp.recycle()
                return
            }
            try {
                if (bmp.width != lastWidth || bmp.height != lastHeight) {
                    lastWidth = bmp.width
                    lastHeight = bmp.height
                    surfaceProducer.setSize(bmp.width, bmp.height)
                    onVideoSizeChanged(bmp.width, bmp.height, "MJPEG")
                }
                val surface = surfaceProducer.surface
                val canvas = if (Build.VERSION.SDK_INT >= 23) {
                    try {
                        surface.lockHardwareCanvas()
                    } catch (_: Throwable) {
                        surface.lockCanvas(null)
                    }
                } else {
                    surface.lockCanvas(null)
                }
                canvas.drawBitmap(bmp, null, Rect(0, 0, bmp.width, bmp.height), null)
                surface.unlockCanvasAndPost(canvas)
            } catch (t: Throwable) {
                Log.w(TAG, "JPEG Surface render failed", t)
            } finally {
                bmp.recycle()
            }
        }
    }

    private fun splitAnnexBNals(data: ByteArray): List<ByteArray> {
        val nals = ArrayList<ByteArray>(8)
        var start = -1
        var i = 0
        while (i < data.size) {
            if (i + 3 < data.size &&
                data[i] == 0.toByte() &&
                data[i + 1] == 0.toByte() &&
                data[i + 2] == 0.toByte() &&
                data[i + 3] == 1.toByte()
            ) {
                if (start >= 0 && i > start) {
                    nals.add(data.copyOfRange(start, i))
                }
                start = i + 4
                i += 4
                continue
            }
            if (i + 2 < data.size &&
                data[i] == 0.toByte() &&
                data[i + 1] == 0.toByte() &&
                data[i + 2] == 1.toByte()
            ) {
                if (start >= 0 && i > start) {
                    nals.add(data.copyOfRange(start, i))
                }
                start = i + 3
                i += 3
                continue
            }
            i += 1
        }
        if (start >= 0 && start < data.size) {
            nals.add(data.copyOfRange(start, data.size))
        }
        return nals
    }
}
