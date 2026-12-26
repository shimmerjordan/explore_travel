package com.explorejournal.explore_journal

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import android.provider.DocumentsContract
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File

/**
 * 让用户挑个地方，把一个现成的文件存过去。对端是 `share_file.dart`。
 *
 * file_picker 也会存，但要先把整个文件读进内存再交过来：带照片的备份几百兆，手机当场就闪退了。
 * 这里一段一段地抄。
 */
internal class SaveFile(private val activity: Activity) : MethodChannel.MethodCallHandler {
    private var pending: Pair<File, MethodChannel.Result>? = null

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (pending != null) return result.error("busy", "保存窗口已经开着", null)
        val file = File(call.arguments as String)
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT)
            .addCategory(Intent.CATEGORY_OPENABLE)
            // 说成别的类型，有的系统会在文件名后面再添一个扩展名。
            .setType("application/octet-stream")
            .putExtra(Intent.EXTRA_TITLE, file.name)
        pending = file to result
        try {
            activity.startActivityForResult(intent, PICK)
        } catch (e: ActivityNotFoundException) {
            pending = null
            result.error("no_picker", e.message, null)
        }
    }

    /** 存好了回 true，用户没存回 false。 */
    fun onResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode != PICK) return
        val (file, result) = pending ?: return
        pending = null
        val to = data?.data
        if (resultCode != Activity.RESULT_OK || to == null) return result.success(false)
        Thread {
            val resolver = activity.contentResolver
            val done = runCatching {
                resolver.openOutputStream(to)!!.use { out ->
                    file.inputStream().use { it.copyTo(out, 1 shl 18) }
                }
            }
            // 空间不够之类的写到一半，别留个打不开的在那儿。
            if (done.isFailure) runCatching { DocumentsContract.deleteDocument(resolver, to) }
            activity.runOnUiThread {
                done.fold({ result.success(true) }) { result.error("write", it.message, null) }
            }
        }.start()
    }

    companion object {
        const val PICK = 0x5a11
    }
}
