package com.explorejournal.explore_journal

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.core.content.FileProvider
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.security.MessageDigest
import java.util.zip.ZipFile

/** 应用内更新里只有原生做得了的事：看自己和安装包的底细、叫起系统安装器。对端是 `app_update.dart`。 */
internal class AppUpdate(private val activity: Activity) : MethodChannel.MethodCallHandler {
    private val pm = activity.packageManager

    /** 正等着系统那一页的结果。装成功的话进程已经没了，等不到。 */
    private var waiting: MethodChannel.Result? = null

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "self" -> background(result, ::self)
            "inspect" -> background(result) { inspect(call.arguments as String) }
            "allow" -> allow(result)
            "install" -> install(File(call.arguments as String), result)
            else -> result.notImplemented()
        }
    }

    /** 核对签名要把整个安装包读一遍，不能放在界面线程上。 */
    private fun background(result: MethodChannel.Result, work: () -> Any?) {
        Thread {
            val done = runCatching(work)
            activity.runOnUiThread {
                done.fold(result::success) { result.error("failed", it.message, null) }
            }
        }.start()
    }

    @Suppress("DEPRECATION")
    private fun self(): Map<String, Any?> {
        val info = pm.getPackageInfo(activity.packageName, PackageManager.GET_SIGNATURES)
        val net = activity.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
        val apk = File(activity.applicationInfo.sourceDir)
        return describe(info) + mapOf(
            "path" to apk.path,
            "size" to apk.length(),
            "abis" to ZipFile(apk).use { zip ->
                zip.entries().asSequence().map { it.name }
                    .filter { it.endsWith("/libflutter.so") }.map { it.split("/")[1] }.toList()
            },
            "free" to activity.cacheDir.usableSpace,
            "online" to (net.activeNetwork != null),
            "metered" to net.isActiveNetworkMetered,
            "mayInstall" to mayInstall(),
        )
    }

    /** 安装包读不懂时返回空。 */
    @Suppress("DEPRECATION")
    private fun inspect(path: String): Map<String, Any?>? =
        pm.getPackageArchiveInfo(path, PackageManager.GET_SIGNATURES)?.let(::describe)

    // Android 9 上按新接口读安装包拿不到签名，旧的这个从头到尾都能用。
    @Suppress("DEPRECATION")
    private fun describe(info: PackageInfo): Map<String, Any?> = mapOf(
        "package" to info.packageName,
        "version" to info.versionName,
        "build" to info.versionCode,
        "minSdk" to (info.applicationInfo?.minSdkVersion ?: 0),
        "signer" to info.signatures.orEmpty().map { cert ->
            MessageDigest.getInstance("SHA-256").digest(cert.toByteArray())
                .joinToString("") { "%02x".format(it) }
        }.sorted().joinToString(","),
    )

    private fun mayInstall() =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.O || pm.canRequestPackageInstalls()

    /** 打开「允许安装未知应用」那一页，回来后报告现在让不让。没有这一页的系统返回空。 */
    private fun allow(result: MethodChannel.Result) = launch(
        ALLOW, result,
        Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
            Uri.parse("package:${activity.packageName}")))

    @Suppress("DEPRECATION")
    private fun install(apk: File, result: MethodChannel.Result) {
        val uri = FileProvider.getUriForFile(activity, "${activity.packageName}.update", apk)
        fun open(action: String) = Intent(action)
            .setDataAndType(uri, "application/vnd.android.package-archive")
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            // 安卓 9 让安装器把失败的代码交回来，由我们说成人话，装好了靠 [UpdatedReceiver] 回到
            // 应用。10 起后台开不了界面，留着安装器自己的结果页，那上面有「打开」。
            .putExtra(Intent.EXTRA_RETURN_RESULT, Build.VERSION.SDK_INT < Build.VERSION_CODES.Q)
            // 沿用第一次装的时候登记的来源：有的车机只放行自家安装器装过的应用。
            .putExtra(Intent.EXTRA_INSTALLER_PACKAGE_NAME,
                pm.getInstallerPackageName(activity.packageName))
        launch(INSTALL, result, open(Intent.ACTION_INSTALL_PACKAGE), open(Intent.ACTION_VIEW))
    }

    /** 挨个试 [intents]，用第一个有人接的；都没人接就返回 "missing"。 */
    private fun launch(request: Int, result: MethodChannel.Result, vararg intents: Intent) {
        waiting?.success(null)
        waiting = null
        for (intent in intents) {
            try {
                activity.startActivityForResult(intent, request)
                waiting = result
                return
            } catch (_: ActivityNotFoundException) {
            }
        }
        result.success("missing")
    }

    fun onResult(request: Int, code: Int, data: Intent?) {
        val answer: Any? = when (request) {
            ALLOW -> mayInstall()
            // 装失败时带着 PackageManager.INSTALL_FAILED_* 的代码；用户取消没有。
            INSTALL -> data?.getIntExtra("android.intent.extra.INSTALL_RESULT", 0)
                ?.takeIf { code == Activity.RESULT_FIRST_USER && it != 0 }
            else -> return
        }
        waiting?.success(answer)
        waiting = null
    }

    companion object {
        const val ALLOW = 0x4557
        const val INSTALL = 0x4558
    }
}

/**
 * 装完新版本，系统把旧界面连同进程一起收走，人就被扔在桌面上。安卓 9（车机）还许后台开界面，
 * 自己回来。只管从应用里装的那次：下载的安装包还在，要等下次打开应用才清。
 */
class UpdatedReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) return
        val here = File(context.cacheDir, "update").list().orEmpty().any { it.endsWith(".apk") }
        if (here) context.packageManager.getLaunchIntentForPackage(context.packageName)
            ?.let(context::startActivity)
    }
}
