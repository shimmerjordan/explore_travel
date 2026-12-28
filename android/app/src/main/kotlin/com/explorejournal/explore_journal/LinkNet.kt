package com.explorejournal.explore_journal

import android.app.ActivityManager
import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.provider.Settings
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.IOException
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.Inet4Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketTimeoutException
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/**
 * 手机和车机互联里只有原生做得了的事，对端是 `link_net.dart`。
 *
 * 车机开热点、手机连上去时，那个 Wi-Fi 多半上不了网，安卓就把默认的路留给流量，普通的连接到不了
 * 车机，得把套接字绑到 Wi-Fi 上。Dart 没有这个开关，所以由这里连好，再接到一个只有本机够得着的
 * 端口上。
 */
internal class LinkNet(context: Context) : MethodChannel.MethodCallHandler {
    private val app = context.applicationContext
    private val net = app.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager

    private class Lan(
        val network: Network, val ip: Inet4Address, val bits: Int, val gateway: String?
    ) {
        /** 这个网段的广播地址。 */
        val everyone: InetAddress =
            InetAddress.getByAddress(bytes(number(ip) or mask.inv()))

        private val mask get() = if (bits == 0) 0 else -1 shl (32 - bits)

        fun holds(other: Inet4Address) = number(ip) and mask == number(other) and mask

        private companion object {
            fun number(a: Inet4Address) = a.address.fold(0) { n, b -> n shl 8 or (b.toInt() and 255) }
            fun bytes(n: Int) = ByteArray(4) { (n shr (24 - 8 * it)).toByte() }
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "lans" -> background(result) {
                lans().map {
                    mapOf("ip" to it.ip.hostAddress, "bits" to it.bits, "gateway" to it.gateway)
                }
            }
            "dial" -> background(result) {
                dial(call.argument("host")!!, call.argument("port")!!, call.argument("ms")!!)
            }
            "shout" -> background(result) {
                shout(call.argument("text")!!, call.argument("port")!!, call.argument("ms")!!)
            }
            "name" -> background(result) {
                Settings.Global.getString(app.contentResolver, "device_name")
            }
            "logs" -> background(result, ::logs)
            else -> result.notImplemented()
        }
    }

    private fun background(result: MethodChannel.Result, work: () -> Any?) = pool.execute {
        val done = runCatching(work)
        main.post { done.fold(result::success) { result.error("failed", it.message, null) } }
    }

    /** 连着的 Wi-Fi，上不了网的也算。自己开的热点系统不算「网络」，由 Dart 从网口里看。 */
    @Suppress("DEPRECATION")
    private fun lans(): List<Lan> = net.allNetworks.flatMap { network ->
        val can = net.getNetworkCapabilities(network)
        val link = net.getLinkProperties(network)
        if (can == null || link == null || !can.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
            can.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) return@flatMap emptyList()
        val gateway = link.routes.firstOrNull {
            it.isDefaultRoute && it.gateway is Inet4Address && !it.gateway!!.isAnyLocalAddress
        }?.gateway?.hostAddress
        // 有的热点不说自己是网关，发地址的那台就是它。
            ?: if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R)
                link.dhcpServerAddress?.hostAddress else null
        link.linkAddresses.mapNotNull {
            (it.address as? Inet4Address)?.let { ip -> Lan(network, ip, it.prefixLength, gateway) }
        }
    }

    /** 替 Dart 连上去，返回本机上接着它的端口；普通的连接本来就走得通时返回空。连不上就抛错。 */
    private fun dial(host: String, port: Int, ms: Int): Int? {
        if (!host.matches(Regex("[0-9.]+"))) return null
        val there = InetAddress.getByName(host) as? Inet4Address ?: return null
        val lan = lans().firstOrNull { it.holds(there) } ?: return null
        if (lan.network == net.activeNetwork) return null
        val far = Socket()
        try {
            lan.network.bindSocket(far)
        } catch (_: IOException) {
            // 开着的 VPN 不许别人绕过它。照普通的连，看它放不放行。
            quietly(far::close)
            return null
        }
        try {
            far.connect(InetSocketAddress(there, port), ms)
            val door = ServerSocket(0, 1, InetAddress.getByAddress(byteArrayOf(127, 0, 0, 1)))
            door.soTimeout = ms
            pool.execute {
                try {
                    pipe(door.use { it.accept() }, far)
                } catch (_: IOException) {
                    quietly(far::close)
                }
            }
            return door.localPort
        } catch (e: IOException) {
            quietly(far::close)
            throw e
        }
    }

    /** 把两头接通，一头关了另一头也跟着关。 */
    private fun pipe(near: Socket, far: Socket) {
        near.tcpNoDelay = true
        far.tcpNoDelay = true
        fun copy(from: Socket, to: Socket) {
            try {
                from.getInputStream().copyTo(to.getOutputStream(), 64 * 1024)
                to.shutdownOutput()
            } catch (_: IOException) {
                quietly(near::close)
                quietly(far::close)
            }
        }
        val back = pool.submit { copy(far, near) }
        copy(near, far)
        // 这头说完了，那头可能还有最后几句。等不到就是它已经不在了。
        quietly { back.get(5, TimeUnit.SECONDS) }
        quietly(near::close)
        quietly(far::close)
    }

    /** 在每个 Wi-Fi 里喊几声。有人应了就只再等一小会儿，没人应喊满 [ms]。 */
    private fun shout(text: String, port: Int, ms: Int): List<Map<String, String>> {
        val heard = ConcurrentHashMap<String, String>()
        lans().map { lan -> pool.submit { quietly { shout(lan, text, port, ms, heard) } } }
            .forEach { it.get() }
        return heard.map { (host, reply) -> mapOf("host" to host, "text" to reply) }
    }

    private fun shout(
        lan: Lan, text: String, port: Int, ms: Int, heard: MutableMap<String, String>
    ) = DatagramSocket().use { udp ->
        lan.network.bindSocket(udp)
        udp.broadcast = true
        val said = text.toByteArray()
        val to = listOfNotNull(InetAddress.getByAddress(ByteArray(4) { -1 }), lan.everyone,
            lan.gateway?.let(InetAddress::getByName))
        var now = SystemClock.elapsedRealtime()
        var end = now + ms
        var again = now
        while (now < end) {
            if (now >= again) {
                for (host in to) {
                    quietly { udp.send(DatagramPacket(said, said.size, host, port)) }
                }
                again = now + 400
            }
            udp.soTimeout = (minOf(end, again) - now).toInt().coerceAtLeast(1)
            val reply = DatagramPacket(ByteArray(512), 512)
            try {
                udp.receive(reply)
                heard[reply.address.hostAddress!!] = String(reply.data, 0, reply.length)
                end = minOf(end, SystemClock.elapsedRealtime() + 250)
            } catch (_: SocketTimeoutException) {
            }
            now = SystemClock.elapsedRealtime()
        }
    }

    /** 系统替这个应用记下的日志。闪退、被系统杀掉，原因多半只有这里有。 */
    private fun logs(): String = buildString {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val manager = app.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
            for (exit in manager.getHistoricalProcessExitReasons(null, 0, 10)) appendLine(exit)
        }
        val logcat = ProcessBuilder(
            "logcat", "-d", "-v", "threadtime", "-t", "3000", "-b", "main,system,crash")
            .redirectErrorStream(true).start()
        append(logcat.inputStream.bufferedReader().use { it.readText() })
    }

    private companion object {
        // 连着的时候一直占着两条线程，不能和别的事抢固定的几条。
        val pool = Executors.newCachedThreadPool()
        val main = Handler(Looper.getMainLooper())

        inline fun quietly(work: () -> Unit) {
            try {
                work()
            } catch (_: Exception) {
            }
        }
    }
}
