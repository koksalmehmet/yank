// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

package com.thepatientzero.yank.sync

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Build
import android.os.SystemClock
import android.util.Log
import com.thepatientzero.yank.data.StoredSyncConfig
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.io.IOException
import java.net.Inet4Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Socket
import java.security.MessageDigest
import java.util.concurrent.ConcurrentHashMap

internal class LanTypeOn(context: Context) {
    private class Sighting(val host: InetAddress, val port: Int, val token: String, val seenAtMs: Long)

    private val manager: NsdManager? = context.applicationContext.getSystemService(NsdManager::class.java)
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val lock = Any()
    private val sightings = ConcurrentHashMap<String, Sighting>()
    private val known = ConcurrentHashMap<String, String>()
    private val pending = ArrayDeque<String>()
    private var resolving = false
    private var generation = 0
    private var users = 0
    private var discovery: NsdManager.DiscoveryListener? = null
    private var refresh: Job? = null

    fun acquire() {
        synchronized(lock) {
            users += 1
            if (users == 1) begin()
        }
    }

    fun release() {
        synchronized(lock) {
            if (users == 0) return
            users -= 1
            if (users == 0) end()
        }
    }

    private fun begin() {
        val nsd = manager ?: return
        val listener = object : NsdManager.DiscoveryListener {
            override fun onDiscoveryStarted(serviceType: String) = Unit

            override fun onDiscoveryStopped(serviceType: String) = Unit

            override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) {
                Log.w(TAG, "Looking for computers on the network did not start ($errorCode)")
            }

            override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) {
                Log.w(TAG, "Looking for computers on the network did not stop cleanly ($errorCode)")
            }

            override fun onServiceFound(serviceInfo: NsdServiceInfo) {
                if (!serviceInfo.serviceType.startsWith(SERVICE_TYPE)) return
                known[serviceInfo.serviceName] = serviceInfo.serviceType
                enqueue(serviceInfo.serviceName)
            }

            override fun onServiceLost(serviceInfo: NsdServiceInfo) {
                known.remove(serviceInfo.serviceName)
                sightings.remove(serviceInfo.serviceName)
            }
        }
        try {
            nsd.discoverServices(SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, listener)
        } catch (error: IllegalArgumentException) {
            Log.w(TAG, "Looking for computers on the network could not start: ${error.message}")
            return
        } catch (error: SecurityException) {
            Log.w(TAG, "Looking for computers on the network is not allowed: ${error.message}")
            return
        }
        discovery = listener
        refresh = scope.launch {
            while (isActive) {
                delay(REFRESH_MS)
                known.keys.forEach { enqueue(it) }
            }
        }
    }

    private fun end() {
        refresh?.cancel()
        refresh = null
        val listener = discovery
        discovery = null
        if (listener != null) {
            try {
                manager?.stopServiceDiscovery(listener)
            } catch (error: IllegalArgumentException) {
                Log.w(TAG, "Looking for computers on the network was already stopped: ${error.message}")
            }
        }
        synchronized(lock) {
            generation += 1
            pending.clear()
            resolving = false
            known.clear()
            sightings.clear()
        }
    }

    private fun enqueue(name: String) {
        synchronized(lock) {
            if (name !in pending) pending.addLast(name)
        }
        resolveNext()
    }

    private fun resolveNext() {
        val (name, epoch) = synchronized(lock) {
            if (resolving) return
            val next = pending.removeFirstOrNull() ?: return
            resolving = true
            next to generation
        }
        val type = known[name]
        val nsd = manager
        if (type == null || nsd == null) {
            resolved(epoch)
            return
        }
        val request = NsdServiceInfo().apply {
            serviceName = name
            serviceType = type
        }
        try {
            nsd.resolveService(
                request,
                object : NsdManager.ResolveListener {
                    override fun onResolveFailed(serviceInfo: NsdServiceInfo, errorCode: Int) {
                        Log.w(TAG, "A computer on the network could not be looked up ($errorCode)")
                        resolved(epoch)
                    }

                    override fun onServiceResolved(serviceInfo: NsdServiceInfo) {
                        remember(serviceInfo, epoch)
                        resolved(epoch)
                    }
                },
            )
        } catch (error: IllegalArgumentException) {
            Log.w(TAG, "A computer on the network could not be looked up: ${error.message}")
            resolved(epoch)
        }
    }

    private fun resolved(epoch: Int) {
        synchronized(lock) {
            if (epoch != generation) return
            resolving = false
        }
        resolveNext()
    }

    private fun remember(info: NsdServiceInfo, epoch: Int) {
        val attributes = info.attributes
        if (attributes["v"]?.toString(Charsets.US_ASCII) != PROTOCOL_VERSION) return
        val token = attributes["t"]?.toString(Charsets.US_ASCII) ?: return
        val host = hostOf(info) ?: return
        val now = System.currentTimeMillis()
        synchronized(lock) {
            if (epoch != generation) return
            sightings.values.removeIf { now - it.seenAtMs > FRESH_MS }
            while (sightings.size >= MAX_SIGHTINGS && !sightings.containsKey(info.serviceName)) {
                val oldest = sightings.entries.minByOrNull { it.value.seenAtMs } ?: break
                sightings.remove(oldest.key)
            }
            sightings[info.serviceName] = Sighting(host, info.port, token, now)
        }
    }

    private fun hostOf(info: NsdServiceInfo): InetAddress? {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            val addresses = info.hostAddresses
            return addresses.firstOrNull { it is Inet4Address } ?: addresses.firstOrNull()
        }
        return info.host
    }

    private fun lanKey(dataKey: ByteArray, computerId: ByteArray): ByteArray = SyncCrypto.hkdfDerive(
        dataKey,
        ByteArray(0),
        SyncCrypto.concat(INFO_LABEL.toByteArray(Charsets.US_ASCII), computerId),
        LAN_KEY_BYTES,
    )

    private fun token(lanKey: ByteArray, window: Long): String =
        SyncCrypto.base64UrlEncode(SyncCrypto.hmacSha256(lanKey, SyncCrypto.u64be(window)).copyOf(TOKEN_BYTES))

    private fun peerFor(lanKey: ByteArray, nowMs: Long): Sighting? {
        val window = nowMs / MS_PER_SECOND / WINDOW_SECONDS
        val wanted = setOf(token(lanKey, window), token(lanKey, window - 1))
        return sightings.values
            .filter { it.token in wanted && nowMs - it.seenAtMs <= FRESH_MS }
            .maxByOrNull { it.seenAtMs }
    }

    suspend fun send(config: StoredSyncConfig, computerIdHex: String, recordIdHex: String, seal: () -> SealedRecord): Boolean =
        withContext(Dispatchers.IO) {
            try {
                val computerId = SyncCrypto.hexDecode(computerIdHex)
                if (computerId.size != SyncCrypto.ID_LENGTH) return@withContext false
                val key = lanKey(config.accountKeys.dataKey, computerId)
                val peer = peerFor(key, System.currentTimeMillis()) ?: return@withContext false
                val recordId = SyncCrypto.hexDecode(recordIdHex)
                val sealed = seal()
                val body = JsonObject(
                    linkedMapOf(
                        "v" to JsonPrimitive(1),
                        "id" to JsonPrimitive(recordIdHex),
                        "salt" to JsonPrimitive(SyncCrypto.base64UrlEncode(sealed.writeSalt)),
                        "ciphertext" to JsonPrimitive(SyncCrypto.base64UrlEncode(sealed.ciphertext)),
                    ),
                ).toString().toByteArray(Charsets.UTF_8)
                if (body.size > MAX_FRAME_BYTES) return@withContext false
                val expected = SyncCrypto.hmacSha256(key, SyncCrypto.concat(ACK_LABEL.toByteArray(Charsets.US_ASCII), recordId))
                exchange(peer, SyncCrypto.concat(SyncCrypto.u32be(body.size), body), expected)
            } catch (error: SyncCryptoException) {
                Log.w(TAG, "The notice could not be prepared for the network: ${error.message}")
                false
            }
        }

    private fun exchange(peer: Sighting, frame: ByteArray, expected: ByteArray): Boolean = try {
        Socket().use { socket ->
            val watchdog = scope.launch {
                delay(ACK_DEADLINE_MS)
                try {
                    socket.close()
                } catch (error: IOException) {
                    Log.w(TAG, "The network connection could not be closed after the deadline: ${error.message}")
                }
            }
            try {
                socket.tcpNoDelay = true
                socket.connect(InetSocketAddress(peer.host, peer.port), CONNECT_TIMEOUT_MS)
                socket.getOutputStream().apply {
                    write(frame)
                    flush()
                }
                val ack = readAck(socket)
                ack != null && MessageDigest.isEqual(ack, expected)
            } finally {
                watchdog.cancel()
            }
        }
    } catch (error: IOException) {
        Log.w(TAG, "The computer did not take the notice over the network: ${error.message}")
        false
    }

    private fun readAck(socket: Socket): ByteArray? {
        val deadline = SystemClock.elapsedRealtime() + ACK_DEADLINE_MS
        val input = socket.getInputStream()
        val ack = ByteArray(ACK_BYTES)
        var read = 0
        while (read < ack.size) {
            val remaining = deadline - SystemClock.elapsedRealtime()
            if (remaining <= 0L) return null
            socket.soTimeout = remaining.toInt()
            val count = input.read(ack, read, ack.size - read)
            if (count < 0) return null
            read += count
        }
        return ack
    }

    private companion object {
        const val TAG = "YankLan"
        const val SERVICE_TYPE = "_yank._tcp"
        const val PROTOCOL_VERSION = "1"
        const val INFO_LABEL = "yank-lan-v1"
        const val ACK_LABEL = "ack"
        const val LAN_KEY_BYTES = 32
        const val TOKEN_BYTES = 16
        const val ACK_BYTES = 32
        const val MS_PER_SECOND = 1_000L
        const val WINDOW_SECONDS = 600L
        const val FRESH_MS = 60_000L
        const val REFRESH_MS = 20_000L
        const val MAX_SIGHTINGS = 256
        const val MAX_FRAME_BYTES = 65_536
        const val CONNECT_TIMEOUT_MS = 400
        const val ACK_DEADLINE_MS = 1_500L
    }
}
