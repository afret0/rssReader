package com.afreto.rss_reader

import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.util.Log
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File

class MainActivity : FlutterFragmentActivity() {
    override fun onResume() {
        super.onResume()
        requestHighRefreshRate()
    }

    private fun requestHighRefreshRate() {
        val display = if (Build.VERSION.SDK_INT >= 30) display
            else @Suppress("DEPRECATION") windowManager.defaultDisplay
        val modes = display?.supportedModes ?: return
        val active = display.mode
        val best = modes
            .filter {
                it.physicalWidth == active.physicalWidth &&
                    it.physicalHeight == active.physicalHeight
            }
            .maxByOrNull { it.refreshRate }
        if (best == null || best.modeId == active.modeId) {
            Log.i(
                "rssReader",
                "skip, 无更高刷新率模式, activeMode: ${active.modeId}, rate: ${active.refreshRate}",
            )
            return
        }
        window.attributes = window.attributes.apply {
            preferredDisplayModeId = best.modeId
        }
        Log.i(
            "rssReader",
            "hit, 请求高刷, mode: ${best.modeId}, rate: ${best.refreshRate}",
        )
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "rss_reader/update")
            .setMethodCallHandler { call, result ->
                if (call.method == "openUrl") {
                    val intent = Intent(
                        Intent.ACTION_VIEW,
                        Uri.parse(call.argument<String>("url")!!)
                    ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    startActivity(intent)
                    result.success("ok")
                    return@setMethodCallHandler
                }
                if (call.method != "installApk") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                if (!packageManager.canRequestPackageInstalls()) {
                    val intent = Intent(
                        Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                        Uri.parse("package:$packageName")
                    ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    startActivity(intent)
                    result.success("need_permission")
                    return@setMethodCallHandler
                }
                val path = call.argument<String>("path")!!
                val uri = FileProvider.getUriForFile(
                    this, "$packageName.update_provider", File(path)
                )
                val intent = Intent(Intent.ACTION_VIEW)
                    .setDataAndType(uri, "application/vnd.android.package-archive")
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION)
                startActivity(intent)
                result.success("ok")
            }
    }

}
