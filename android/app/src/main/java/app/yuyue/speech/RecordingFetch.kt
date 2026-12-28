package app.yuyue.speech

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import app.yuyue.library.Library
import app.yuyue.t
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import org.json.JSONObject
import uniffi.yuyue_core.AudioFile
import uniffi.yuyue_core.AudioImport
import uniffi.yuyue_core.safeLeafName
import java.io.File
import java.io.RandomAccessFile
import java.util.UUID
import java.util.concurrent.TimeUnit

/**
 * 局域网传录音 on Android, as on the iPhone: a Mac with the recording offers it on the local
 * network (`_yuyue-rec._tcp`); this finds it and takes the files over a piece at a time, then
 * brings them in as the same recording, so the synced map and progress are there already. Each
 * request proves the shared secret through 同步 with signed v2 headers instead of sending it.
 */
class RecordingFetch(private val context: Context, private val library: Library) {
    class Offer(val device: String, val base: String, val files: List<Triple<String, Long, Double>>)

    private class InvalidOffer(message: String) : Exception(message)

    private val hosts = HashMap<String, String>()
    private val http = OkHttpClient.Builder().readTimeout(60, TimeUnit.SECONDS).build()
    /** Taking one over: recording id → 0–1. */
    val taking = mutableStateMapOf<String, Double>()
    val problem = mutableStateMapOf<String, String>()
    private var started = false

    fun browse() {
        if (started) return
        started = true
        val nsd = context.getSystemService(Context.NSD_SERVICE) as NsdManager
        nsd.discoverServices("_yuyue-rec._tcp", NsdManager.PROTOCOL_DNS_SD, object : NsdManager.DiscoveryListener {
            override fun onServiceFound(info: NsdServiceInfo) {
                @Suppress("DEPRECATION")
                nsd.resolveService(info, object : NsdManager.ResolveListener {
                    override fun onServiceResolved(r: NsdServiceInfo) {
                        @Suppress("DEPRECATION")
                        val host = r.host?.hostAddress ?: return
                        val h = if (host.contains(':')) "[${host.substringBefore('%')}]" else host
                        synchronized(hosts) { hosts[r.serviceName] = "http://$h:${r.port}" }
                    }
                    override fun onResolveFailed(r: NsdServiceInfo, code: Int) {}
                })
            }
            override fun onServiceLost(info: NsdServiceInfo) { synchronized(hosts) { hosts.remove(info.serviceName) } }
            override fun onDiscoveryStarted(type: String) {}
            override fun onDiscoveryStopped(type: String) {}
            override fun onStartDiscoveryFailed(type: String, code: Int) {}
            override fun onStopDiscoveryFailed(type: String, code: Int) {}
        })
    }

    private fun get(url: String): Response {
        val httpUrl = url.toHttpUrlOrNull() ?: throw java.io.IOException("bad recording URL")
        val target = httpUrl.encodedPath + (httpUrl.encodedQuery?.let { "?$it" } ?: "")
        val ts = System.currentTimeMillis()
        val nonce = UUID.randomUUID().toString()
        val proof = library.core.lanAuthProof("client", ts, nonce, "GET", target)
        val request = Request.Builder()
            .url(httpUrl)
            .header("x-yuyue-auth", "v2")
            .header("x-yuyue-ts", ts.toString())
            .header("x-yuyue-nonce", nonce)
            .header("x-yuyue-proof", proof)
            .build()
        val response = http.newCall(request).execute()
        val serverProof = response.header("x-yuyue-proof")
        val verified = serverProof != null && runCatching {
            library.core.lanAuthVerify("server", ts, nonce, "GET", target, serverProof)
        }.getOrDefault(false)
        if (!verified) {
            response.close()
            throw java.io.IOException("missing or invalid LAN server proof")
        }
        return response
    }

    /** A device nearby that has recording `id`, when one does. */
    suspend fun offer(id: String): Offer? = withContext(Dispatchers.IO) {
        for ((device, base) in synchronized(hosts) { hosts.toMap() }) {
            val o = runCatching {
                get("$base/has?id=$id").use { r -> if (r.code == 200) JSONObject(r.body!!.string()) else null }
            }.getOrNull() ?: continue
            val arr = o.getJSONArray("files")
            return@withContext Offer(device, base, (0 until arr.length()).map { i -> arr.getJSONObject(i).let { Triple(it.getString("name"), it.getLong("size"), it.getDouble("seconds")) } })
        }
        null
    }

    /** Takes recording `id` over from `offer` and brings it onto the shelf. */
    fun take(id: String, offer: Offer) {
        if (taking.containsKey(id)) return
        taking[id] = 0.0
        problem.remove(id)
        library.scope.launch {
            val failure = withContext(Dispatchers.IO) {
                runCatching {
                    val dir = File(context.cacheDir, "take-$id").apply { mkdirs() }
                    val dirCanonical = dir.canonicalFile
                    if (offer.files.any { !safeLeafName(it.first) }) {
                        throw InvalidOffer(t("对方发来的录音文件名无效，已停止传输"))
                    }
                    var declaredTotal = 0L
                    for (f in offer.files) {
                        val sz = f.second
                        if (sz < 0 || sz > MAX_TAKE_FILE_BYTES || sz > MAX_TAKE_TOTAL_BYTES - declaredTotal) {
                            throw InvalidOffer(t("对方发来的录音文件超出大小上限，已停止传输"))
                        }
                        declaredTotal += sz
                    }
                    val total = declaredTotal.coerceAtLeast(1)
                    var got = 0L
                    val files = mutableListOf<AudioFile>()
                    for ((n, f) in offer.files.withIndex()) {
                        val out = File(dir, f.first).canonicalFile
                        if (!out.path.startsWith(dirCanonical.path + File.separator)) {
                            throw InvalidOffer(t("对方发来的录音文件名无效，已停止传输"))
                        }
                        RandomAccessFile(out, "rw").use { raf ->
                            // Going on from what came before, if a take was cut off.
                            var have = raf.length()
                            raf.seek(have)
                            while (have < f.second) {
                                val bytes = get("${offer.base}/piece?id=$id&n=$n&from=$have").use { r -> if (r.code == 200) r.body!!.bytes() else null }
                                if (bytes == null || bytes.isEmpty()) error("piece")
                                raf.write(bytes)
                                have += bytes.size
                                val p = (got + have).toDouble() / total
                                library.scope.launch { taking[id] = p }
                            }
                        }
                        got += f.second
                        files += AudioFile(out.path, f.third)
                    }
                    val title = runCatching { library.core.book(id).summary.title }.getOrDefault(offer.device)
                    library.core.importAudiobook(AudioImport(files, title, emptyList(), emptyList(), null))
                    dir.deleteRecursively()
                }.exceptionOrNull()
            }
            taking.remove(id)
            if (failure == null) {
                library.reload()
                library.recordings.adopt()
            } else {
                problem[id] = if (failure is InvalidOffer) {
                    failure.message ?: t("传输中断，连接同一 Wi‑Fi 后点击即可继续传输")
                } else {
                    t("传输中断，连接同一 Wi‑Fi 后点击即可继续传输")
                }
            }
        }
    }

    private companion object {
        const val MAX_TAKE_FILE_BYTES = 16L * 1024 * 1024 * 1024
        const val MAX_TAKE_TOTAL_BYTES = 64L * 1024 * 1024 * 1024
    }
}
