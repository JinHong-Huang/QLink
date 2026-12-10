package dev.qlink.qlink_ui

interface QlinkSessionCallback {
    fun onConnected(peerMetaJson: String)
    fun onVideoFrame(kind: Int, width: Int, height: Int, tsMs: Long, payload: ByteArray)
    fun onTelemetry(telemetryJson: String)
    fun onError(message: String)
    fun onClosed(reason: String)
}

object QlinkNativeBridge {
    init {
        System.loadLibrary("qlink_ffi")
    }

    @JvmStatic
    external fun nativeStartRemoteControl(configJson: String, callback: QlinkSessionCallback): Long

    @JvmStatic
    external fun nativeSendMouseMove(handle: Long, x: Int, y: Int, relative: Boolean): Boolean

    @JvmStatic
    external fun nativeSendInputJson(handle: Long, json: String): Boolean

    @JvmStatic
    external fun nativeSendPolicyJson(handle: Long, json: String): Boolean

    @JvmStatic
    external fun nativeRequestKeyframe(handle: Long): Boolean

    @JvmStatic
    external fun nativeStopSession(handle: Long): Boolean

    @JvmStatic
    external fun nativeDiscoverLan(timeoutMs: Int): String

    @JvmStatic
    external fun nativeProbeDevice(configJson: String): String
}
