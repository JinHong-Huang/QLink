package dev.qlink.qlink_ui

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    private var qlinkPlugin: QlinkAndroidPlugin? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val plugin = QlinkAndroidPlugin(applicationContext, flutterEngine.renderer)
        plugin.register(flutterEngine)
        qlinkPlugin = plugin
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        qlinkPlugin?.dispose()
        qlinkPlugin = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
