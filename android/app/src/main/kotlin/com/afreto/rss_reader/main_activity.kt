package com.afreto.rss_reader

import android.app.DownloadManager
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Environment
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
                when (call.method) {
                    "enqueueDownload" -> {
                        result.success(enqueueDownload(
                            call.argument<String>("url")!!,
                            call.argument<String>("fileName")!!,
                            (call.argument<Number>("expectedSize") ?: 0).toLong(),
                        ))
                        return@setMethodCallHandler
                    }
                    "downloadStatus" -> {
                        result.success(downloadStatus(
                            (call.argument<Number>("id") ?: -1).toLong()
                        ))
                        return@setMethodCallHandler
                    }
                    "cancelDownload" -> {
                        cancelDownload(
                            (call.argument<Number>("id") ?: -1).toLong(),
                            call.argument<String>("fileName") ?: "",
                        )
                        result.success("ok")
                        return@setMethodCallHandler
                    }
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

    private fun downloadPrefs() = getSharedPreferences("update_downloads", MODE_PRIVATE)

    private fun enqueueDownload(url: String, fileName: String, expectedSize: Long): Long {
        val dm = getSystemService(DOWNLOAD_SERVICE) as DownloadManager
        val prefs = downloadPrefs()
        val oldId = prefs.getLong(fileName, -1L)
        if (oldId >= 0) {
            val cursor = dm.query(DownloadManager.Query().setFilterById(oldId))
            cursor.use {
                if (it.moveToFirst()) {
                    val status = it.getInt(it.getColumnIndexOrThrow(DownloadManager.COLUMN_STATUS))
                    if (status == DownloadManager.STATUS_PENDING ||
                        status == DownloadManager.STATUS_RUNNING ||
                        status == DownloadManager.STATUS_PAUSED
                    ) {
                        Log.i("rssReader", "hit, 续用系统下载任务, fileName: $fileName, id: $oldId, status: $status")
                        return oldId
                    }
                    val localUri = it.getString(it.getColumnIndexOrThrow(DownloadManager.COLUMN_LOCAL_URI))
                    val file = localUri?.let { uri -> File(Uri.parse(uri).path ?: "") }
                    if (status == DownloadManager.STATUS_SUCCESSFUL &&
                        file != null && file.exists() &&
                        (expectedSize <= 0 || file.length() == expectedSize)
                    ) {
                        Log.i("rssReader", "hit, 系统下载任务已完成复用, fileName: $fileName, id: $oldId")
                        return oldId
                    }
                }
            }
            dm.remove(oldId)
            prefs.edit().remove(fileName).apply()
        }
        val dest = File(getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS), fileName)
        if (dest.exists()) dest.delete()
        val request = DownloadManager.Request(Uri.parse(url))
            .setTitle("rssReader 更新包")
            .setNotificationVisibility(DownloadManager.Request.VISIBILITY_VISIBLE)
            .setDestinationInExternalFilesDir(this, Environment.DIRECTORY_DOWNLOADS, fileName)
            .setAllowedOverMetered(true)
            .setAllowedOverRoaming(true)
        val id = dm.enqueue(request)
        prefs.edit().putLong(fileName, id).apply()
        Log.i("rssReader", "hit, 更新包交系统下载器, fileName: $fileName, id: $id")
        return id
    }

    private fun downloadStatus(id: Long): Map<String, Any?> {
        val dm = getSystemService(DOWNLOAD_SERVICE) as DownloadManager
        val cursor = dm.query(DownloadManager.Query().setFilterById(id))
        cursor.use {
            if (!it.moveToFirst()) {
                return mapOf("status" to -1)
            }
            return mapOf(
                "status" to it.getInt(it.getColumnIndexOrThrow(DownloadManager.COLUMN_STATUS)),
                "downloaded" to it.getLong(it.getColumnIndexOrThrow(DownloadManager.COLUMN_BYTES_DOWNLOADED_SO_FAR)),
                "total" to it.getLong(it.getColumnIndexOrThrow(DownloadManager.COLUMN_TOTAL_SIZE_BYTES)),
                "reason" to it.getInt(it.getColumnIndexOrThrow(DownloadManager.COLUMN_REASON)),
                "localUri" to it.getString(it.getColumnIndexOrThrow(DownloadManager.COLUMN_LOCAL_URI)),
            )
        }
    }

    private fun cancelDownload(id: Long, fileName: String) {
        val dm = getSystemService(DOWNLOAD_SERVICE) as DownloadManager
        dm.remove(id)
        if (fileName.isNotEmpty()) downloadPrefs().edit().remove(fileName).apply()
        Log.i("rssReader", "done, 已取消系统下载任务, id: $id, fileName: $fileName")
    }
}
