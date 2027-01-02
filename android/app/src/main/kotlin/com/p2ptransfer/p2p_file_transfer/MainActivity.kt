package com.p2ptransfer.p2p_file_transfer

import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.content.pm.Signature
import android.graphics.Bitmap
import android.media.MediaMetadataRetriever
import android.os.Build
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.concurrent.Executors

class MainActivity : FlutterFragmentActivity() {
    private companion object {
        val thumbnailExecutor = Executors.newFixedThreadPool(2)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.filebeam/app_update")
            .setMethodCallHandler { call, result ->
                if (call.method != "verifyUpdate") {
                    result.notImplemented()
                } else {
                    val path = call.argument<String>("path")
                    val build = call.argument<Number>("build")?.toLong()
                    thumbnailExecutor.execute {
                        val status = try {
                            if (path == null || build == null) "invalid" else checkUpdate(path, build)
                        } catch (_: Exception) {
                            "invalid"
                        }
                        runOnUiThread { result.success(status) }
                    }
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "com.filebeam/media_thumbnail")
            .setMethodCallHandler { call, result ->
                if (call.method != "video") {
                    result.notImplemented()
                } else {
                    val path = call.argument<String>("path")
                    if (path == null) {
                        result.success(null)
                    } else {
                        thumbnailExecutor.execute {
                            val bytes = try {
                                val retriever = MediaMetadataRetriever()
                                try {
                                    retriever.setDataSource(path)
                                    val bitmap = if (Build.VERSION.SDK_INT >= 27) {
                                        retriever.getScaledFrameAtTime(
                                            0, MediaMetadataRetriever.OPTION_CLOSEST_SYNC, 112, 112
                                        )
                                    } else {
                                        retriever.getFrameAtTime(0, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
                                    }
                                    if (bitmap == null) null else {
                                        try {
                                            val output = ByteArrayOutputStream()
                                            bitmap.compress(Bitmap.CompressFormat.PNG, 100, output)
                                            output.toByteArray()
                                        } finally {
                                            bitmap.recycle()
                                        }
                                    }
                                } finally {
                                    retriever.release()
                                }
                            } catch (_: Exception) {
                                null
                            }
                            runOnUiThread { result.success(bytes) }
                        }
                    }
                }
            }
    }
    @Suppress("DEPRECATION")
    private fun checkUpdate(path: String, build: Long): String {
        val file = File(path).canonicalFile
        if (file.parentFile != cacheDir.canonicalFile || !file.name.startsWith("filebeam-update-")) {
            return "invalid"
        }
        val flags = if (Build.VERSION.SDK_INT >= 28) PackageManager.GET_SIGNING_CERTIFICATES
            else PackageManager.GET_SIGNATURES
        val archive = packageManager.getPackageArchiveInfo(file.path, flags) ?: return "invalid"
        val installed = packageManager.getPackageInfo(packageName, flags)
        if (archive.packageName != packageName ||
            versionCode(archive) != build || build <= versionCode(installed)) {
            return "invalid"
        }
        val currentSigners = signers(installed)
        return if (currentSigners.isNotEmpty() && signers(archive) == currentSigners) {
            "compatible"
        } else {
            "differentSigner"
        }
    }

    @Suppress("DEPRECATION")
    private fun signers(info: PackageInfo): Set<Signature> =
        (if (Build.VERSION.SDK_INT >= 28) info.signingInfo?.apkContentsSigners else info.signatures)
            ?.toSet() ?: emptySet()

    @Suppress("DEPRECATION")
    private fun versionCode(info: PackageInfo): Long =
        if (Build.VERSION.SDK_INT >= 28) info.longVersionCode else info.versionCode.toLong()
}
