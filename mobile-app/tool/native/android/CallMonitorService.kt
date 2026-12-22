package io.u30air.u30air_app

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import org.json.JSONObject
import java.io.IOException
import java.net.HttpURLConnection
import java.net.InetAddress
import java.net.Proxy
import java.net.URI
import java.security.MessageDigest
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit
import javax.net.ssl.HttpsURLConnection
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLHandshakeException
import javax.net.ssl.SSLPeerUnverifiedException
import javax.net.ssl.X509TrustManager

// Resolve only numeric literals. Never authorize HTTP based on a DNS result.
private fun localHost(host: String): Boolean {
    if (host.equals("localhost", ignoreCase = true)) return true
    val literal = host.removeSurrounding("[", "]")
    if (':' in literal) {
        if (!literal.matches(Regex("[0-9a-fA-F:]+"))) return false
        val address = InetAddress.getByName(literal)
        return address.isLoopbackAddress || address.isLinkLocalAddress ||
            (address.address.size == 16 && (address.address[0].toInt() and 0xfe) == 0xfc)
    }
    val octets = literal.split('.').map { part ->
        val n = part.toIntOrNull() ?: return false
        if (n !in 0..255 || part != n.toString()) return false
        n
    }
    if (octets.size != 4) return false
    return when (octets[0]) {
        10, 127 -> true
        172 -> octets[1] in 16..31
        192 -> octets[1] == 168
        100 -> octets[1] in 64..127
        else -> false
    }
}

internal object CallMonitorRuntime {
    // Deliberately not a data class: never stringify credentials.
    class Config(
        val url: String,
        val bearerToken: String,
        val trustLevel: String,
        val pinnedSha256: String?,
        val expectedDeviceId: String,
        val deviceName: String,
        val customHeaders: Map<String, String>,
        val lockScreenPrivate: Boolean = true
    ) {
        fun endpoint(): URI {
            val uri = URI(url).parseServerAuthority()
            require(!uri.host.isNullOrEmpty() && uri.rawUserInfo == null)
            require(uri.port == -1 || uri.port in 1..65535)
            require(uri.rawFragment == null && uri.rawQuery == null)
            when (uri.scheme?.lowercase()) {
                "http" -> require(trustLevel == "manualLanHttp" && localHost(uri.host))
                "https" -> when (trustLevel) {
                    "pinnedHttps" -> require(pinnedSha256?.matches(Regex("[0-9a-fA-F]{64}")) == true)
                    "trustedHttps", "trustedTailscale", "manualLanHttp" -> Unit
                    else -> throw IllegalArgumentException()
                }
                else -> throw IllegalArgumentException()
            }
            return uri
        }
    }

    @Volatile private var config: Config? = null
    private var generation = 0L
    private var running = false
    private var permissionDenied = false
    private var lastError: String? = null
    private var lockScreenPrivate = true

    @Synchronized fun begin(value: Config) {
        generation++
        config = value
        lockScreenPrivate = value.lockScreenPrivate
        running = false
        permissionDenied = false
        lastError = null
    }

    @Synchronized fun activate(): Long? {
        if (config == null) return null
        running = true
        return generation
    }

    @Synchronized fun current(id: Long): Config? = if (id == generation) config else null

    @Synchronized fun stopped(id: Long) = id == generation && config == null

    @Synchronized fun update(id: Long, error: String?) {
        if (id == generation && running) lastError = error
    }

    @Synchronized fun permissionGranted() {
        if (permissionDenied) lastError = null
        permissionDenied = false
    }

    @Synchronized fun stop(error: String? = null, denied: Boolean = false, id: Long? = null) {
        if (id != null && generation != id) return
        config = null
        running = false
        if (error != null || !permissionDenied) {
            lastError = error
            permissionDenied = denied
        }
    }

    @Synchronized fun status(): Map<String, Any?> = mapOf(
        "supported" to true, "running" to running, "permissionDenied" to permissionDenied,
        "lockScreenPrivate" to lockScreenPrivate, "lastError" to lastError
    )
}

private class LeafPin(hex: String) : X509TrustManager {
    private val expected = hex.chunked(2).map { it.toInt(16).toByte() }.toByteArray()

    override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?) {
        val leaf = chain?.firstOrNull() ?: throw CertificateException()
        val digest = MessageDigest.getInstance("SHA-256").digest(leaf.encoded)
        if (!MessageDigest.isEqual(expected, digest)) throw CertificateException()
    }

    override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?) {
        throw CertificateException()
    }

    override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
}

private class MonitorFailure(val reason: String, val denied: Boolean = false) : Exception()
private typealias CallKey = Pair<String, String>

class CallMonitorService : Service() {
    companion object {
        const val ACTION_START = "io.u30air.call_monitor.START"
        const val ACTION_STOP = "io.u30air.call_monitor.STOP"
        private const val MONITOR = "u30air_monitor"
        private const val INCOMING = "u30air_incoming"
        private const val ONGOING_ID = 4100
        private const val MISSING_CONFIG = "监听配置已失效，请重新开启"
        private val blockedHeaders = setOf(
            "authorization", "proxy-authorization", "cookie", "host", "content-length",
            "transfer-encoding", "origin", "referer", "connection", "content-type"
        )
    }

    private val runtime = CallMonitorRuntime
    private val main = Handler(Looper.getMainLooper())
    private val executor = Executors.newSingleThreadScheduledExecutor { task ->
        Thread(task, "U30Air-call-monitor").apply { isDaemon = true }
    }
    private var polling: ScheduledFuture<*>? = null
    @Volatile private var activeRequest: HttpURLConnection? = null
    private var session = -1L
    private val notifications by lazy { getSystemService(NOTIFICATION_SERVICE) as NotificationManager }
    // Only the main thread changes notification IDs or processes lifecycle events.
    private val seen = mutableMapOf<CallKey, Int>()
    private var nextId = ONGOING_ID + 1

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action != ACTION_START) {
            finish(if (intent?.action == ACTION_STOP) null else MISSING_CONFIG)
            return START_NOT_STICKY
        }
        val id = runtime.activate()
        if (id == null) {
            finish(MISSING_CONFIG)
            return START_NOT_STICKY
        }
        session = id
        cancelPolling()
        try {
            if (Build.VERSION.SDK_INT >= 26) {
                notifications.createNotificationChannel(
                    NotificationChannel(MONITOR, "来电监听", NotificationManager.IMPORTANCE_LOW)
                )
                notifications.createNotificationChannel(
                    NotificationChannel(INCOMING, "VoWiFi 来电", NotificationManager.IMPORTANCE_HIGH)
                )
            }
            startForeground(ONGOING_ID, builder(MONITOR)
                .setContentText("正在监听 VoWiFi 来电").setOngoing(true).build())
            polling = executor.scheduleAtFixedRate({ poll(id) }, 0, 8000, TimeUnit.MILLISECONDS)
        } catch (_: RuntimeException) {
            finish("系统未允许启动来电监听")
        }
        return START_NOT_STICKY
    }

    private fun poll(id: Long) {
        val config = runtime.current(id)
        if (config == null) {
            if (runtime.stopped(id)) fail(id, MonitorFailure(MISSING_CONFIG))
            return
        }
        try {
            if (Build.VERSION.SDK_INT >= 33 &&
                checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
            ) throw MonitorFailure("通知权限已撤销，来电监听已停止", true)
            val base = config.endpoint()
            val ping = request(id, config, base, authenticated = false)
            if (!ping.successful() || ping.opt("service") != "u30air-webui") {
                throw MonitorFailure("无法确认设备服务，来电监听已停止")
            }
            if (config.expectedDeviceId.isNotEmpty() && ping.opt("device_id") != config.expectedDeviceId) {
                throw MonitorFailure("设备身份不匹配，来电监听已停止")
            }
            val response = request(id, config, base, authenticated = true)
            if (!response.successful()) throw IOException()
            val calls = ringing(response.getJSONObject("status"), config.lockScreenPrivate)
            runtime.update(id, null)
            main.post {
                if (runtime.current(id) != null && session == id) {
                    try {
                        showCalls(calls)
                    } catch (_: RuntimeException) {
                        finish("无法显示来电通知，请检查系统权限")
                    }
                }
            }
        } catch (error: MonitorFailure) {
            fail(id, error)
        } catch (_: SSLHandshakeException) {
            fail(id, MonitorFailure("设备证书校验失败，来电监听已停止"))
        } catch (_: SSLPeerUnverifiedException) {
            fail(id, MonitorFailure("设备身份校验失败，来电监听已停止"))
        } catch (_: Exception) {
            runtime.update(id, "暂时无法读取来电状态，正在重试")
        }
    }

    private fun JSONObject.successful(): Boolean = when (opt("ok")) {
        true, 1, "1" -> true
        else -> false
    }

    private fun request(
        id: Long, config: CallMonitorRuntime.Config, base: URI, authenticated: Boolean
    ): JSONObject {
        if (runtime.current(id) !== config) throw IOException()
        val url = base.resolve(if (authenticated) "/api/call" else "/api/ping").toURL()
        val conn = url.openConnection(Proxy.NO_PROXY) as HttpURLConnection
        activeRequest = conn
        try {
            conn.instanceFollowRedirects = false
            conn.requestMethod = if (authenticated) "POST" else "GET"
            conn.useCaches = false
            conn.connectTimeout = 3500
            conn.readTimeout = 4000
            conn.setRequestProperty("Accept", "application/json")
            if (config.trustLevel == "pinnedHttps") {
                val tls = SSLContext.getInstance("TLS")
                tls.init(null, arrayOf(LeafPin(requireNotNull(config.pinnedSha256))), null)
                (conn as HttpsURLConnection).sslSocketFactory = tls.socketFactory
                conn.setHostnameVerifier { host, _ ->
                    host.removeSurrounding("[", "]").equals(
                        base.host.removeSurrounding("[", "]"), ignoreCase = true
                    )
                }
            }
            if (authenticated) {
                conn.doOutput = true
                for ((key, value) in config.customHeaders) {
                    if (key.lowercase() !in blockedHeaders && key.matches(Regex("[A-Za-z0-9!#$%&'*+.^_`|~-]+")) &&
                        value.none { it.code < 32 || it.code == 127 }
                    ) conn.setRequestProperty(key, value)
                }
                val body = """{"method":"vowifi.status","req":{}}""".toByteArray()
                conn.setFixedLengthStreamingMode(body.size)
                conn.setRequestProperty("Content-Type", "application/json")
                if (runtime.current(id) !== config) throw IOException()
                conn.setRequestProperty("Authorization", "Bearer " + config.bearerToken)
                conn.outputStream.use { it.write(body) }
            }
            when (conn.responseCode) {
                401, 403 -> throw MonitorFailure("登录已失效，来电监听已停止")
                in 300..399 -> throw MonitorFailure("设备地址发生跳转，来电监听已停止")
                200 -> Unit
                else -> throw IOException()
            }
            return conn.inputStream.bufferedReader(Charsets.UTF_8).use { reader ->
                val json = StringBuilder()
                val buffer = CharArray(4096)
                while (true) {
                    val count = reader.read(buffer)
                    if (count < 0) break
                    if (json.length + count > 1024 * 1024 || runtime.current(id) == null) throw IOException()
                    json.append(buffer, 0, count)
                }
                JSONObject(json.toString())
            }
        } finally {
            activeRequest = null
            conn.disconnect()
        }
    }

    private fun ringing(status: JSONObject, privateMode: Boolean): Map<CallKey, String> {
        val calls = mutableMapOf<CallKey, String>()
        fun collect(line: JSONObject) {
            val call = line.optJSONObject("active_call") ?: return
            if (!call.optString("state").equals("ringing", true) ||
                !call.optString("direction").equals("incoming", true)) return
            val callId = call.optString("call_id").trim()
            if (callId.isEmpty()) return
            val lineId = call.optString("line_id").ifBlank { line.optString("line_id") }
            calls[lineId to callId] = if (privateMode) "" else call.optString("from")
                .takeIf { it.matches(Regex("\\+?[0-9]{1,15}")) }.orEmpty()
        }
        val lines = status.optJSONArray("lines")
        if (lines == null || lines.length() == 0) collect(status)
        else for (i in 0 until lines.length()) lines.optJSONObject(i)?.let { collect(it) }
        return calls
    }

    @Suppress("DEPRECATION")
    private fun builder(channel: String): Notification.Builder {
        val builder = if (Build.VERSION.SDK_INT >= 26) Notification.Builder(this, channel)
        else Notification.Builder(this).setPriority(
            if (channel == INCOMING) Notification.PRIORITY_HIGH else Notification.PRIORITY_LOW
        )
        val launch = Intent(this, MainActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        return builder.setSmallIcon(android.R.drawable.sym_call_incoming)
            .setContentTitle("U30Air")
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setContentIntent(PendingIntent.getActivity(this, 0, launch, PendingIntent.FLAG_IMMUTABLE))
    }

    private fun showCalls(calls: Map<CallKey, String>) {
        for (key in seen.keys - calls.keys) seen.remove(key)?.let { notifications.cancel(it) }
        for ((key, number) in calls) {
            if (key in seen) continue
            val text = if (number.isEmpty()) "检测到 VoWiFi 来电，请打开 App 查看" else "VoWiFi 来电：$number"
            val publicVersion = builder(INCOMING).setContentText("U30Air 有新来电").build()
            val notification = builder(INCOMING).setContentText(text)
                .setPublicVersion(publicVersion).setCategory(Notification.CATEGORY_CALL)
                .setAutoCancel(true).build()
            val id = nextId++
            notifications.notify(id, notification)
            seen[key] = id
        }
    }

    private fun fail(id: Long, error: MonitorFailure) {
        // Revoke immediately, even if the lifecycle thread is busy. A newer session wins.
        runtime.stop(error.reason, error.denied, id)
        main.post {
            if (session == id && runtime.stopped(id)) stopMonitoring()
        }
    }

    private fun cancelPolling() {
        polling?.cancel(true)
        polling = null
        runCatching { activeRequest?.disconnect() }
        seen.values.forEach { notifications.cancel(it) }
        seen.clear()
    }

    private fun finish(error: String?, denied: Boolean = false) {
        runtime.stop(error, denied)
        stopMonitoring()
    }

    @Suppress("DEPRECATION")
    private fun stopMonitoring() {
        cancelPolling()
        stopForeground(true)
        stopSelf()
    }

    @Suppress("DEPRECATION")
    override fun onDestroy() {
        if (runtime.current(session) != null) runtime.stop()
        cancelPolling()
        executor.shutdownNow()
        main.removeCallbacksAndMessages(null)
        stopForeground(true)
        super.onDestroy()
    }
}
