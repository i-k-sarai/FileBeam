package com.p2ptransfer.p2p_file_transfer

import android.graphics.Bitmap
import android.media.MediaMetadataRetriever
import android.os.Build
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.util.concurrent.Executors

class MainActivity : FlutterFragmentActivity() {
    private companion object {
        val thumbnailExecutor = Executors.newFixedThreadPool(2)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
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
}
